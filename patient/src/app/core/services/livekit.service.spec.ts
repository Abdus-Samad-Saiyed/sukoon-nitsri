import { TestBed, fakeAsync, tick } from '@angular/core/testing';
import { LocalVideoTrack, RemoteTrackPublication, Track, VideoQuality } from 'livekit-client';

import { LiveKitService } from './livekit.service';
import { VIDEO_QUALITY_STORAGE_KEY } from './video-call.types';

describe('LiveKitService quality & device resilience', () => {
  let service: LiveKitService;

  beforeEach(() => {
    localStorage.removeItem(VIDEO_QUALITY_STORAGE_KEY);
    TestBed.configureTestingModule({ providers: [LiveKitService] });
    service = TestBed.inject(LiveKitService);
  });

  afterEach(() => {
    localStorage.removeItem(VIDEO_QUALITY_STORAGE_KEY);
  });

  it('persists video quality selection and applies 1440p60 and 360p to remote & local tracks', async () => {
    const remotePub = Object.create(RemoteTrackPublication.prototype);
    remotePub.kind = Track.Kind.Video;
    remotePub.source = Track.Source.Camera;
    remotePub.setVideoQuality = jasmine.createSpy('setVideoQuality');
    remotePub.setVideoDimensions = jasmine.createSpy('setVideoDimensions');
    remotePub.setVideoFPS = jasmine.createSpy('setVideoFPS');

    const localVideoTrack = {
      isMuted: false,
      getProcessor: () => undefined,
      restartTrack: jasmine.createSpy('restartTrack').and.returnValue(Promise.resolve()),
      sender: null,
    };

    const camera = { track: localVideoTrack, options: { simulcast: true } };
    const publishTrack = jasmine.createSpy('publishTrack').and.callFake(async (_track, options) => {
      camera.options = options;
    });
    const fakeRoom = {
      options: {},
      remoteParticipants: new Map([
        ['peer-1', { trackPublications: new Map([['cam', remotePub]]) }],
      ]),
      localParticipant: {
        getTrackPublication: (source: Track.Source) =>
          source === Track.Source.Camera ? camera : undefined,
        unpublishTrack: jasmine.createSpy('unpublishTrack').and.resolveTo(undefined),
        publishTrack,
      },
      disconnect: jasmine.createSpy('disconnect').and.returnValue(Promise.resolve()),
    };

    (service as unknown as { room: unknown }).room = fakeRoom;

    await service.setVideoQuality('1440p60');
    expect(localStorage.getItem(VIDEO_QUALITY_STORAGE_KEY)).toBe('1440p60');
    expect(remotePub.setVideoQuality).toHaveBeenCalledWith(VideoQuality.HIGH);
    expect(remotePub.setVideoDimensions).not.toHaveBeenCalled();
    expect(remotePub.setVideoFPS).toHaveBeenCalledWith(60);
    expect(publishTrack).toHaveBeenCalledWith(localVideoTrack, jasmine.objectContaining({
      simulcast: false,
      degradationPreference: 'maintain-framerate',
      videoEncoding: { maxBitrate: 8_000_000, maxFramerate: 60 },
    }));
    expect(localVideoTrack.restartTrack).toHaveBeenCalled();

    await service.setVideoQuality('360p');
    expect(localStorage.getItem(VIDEO_QUALITY_STORAGE_KEY)).toBe('360p');
    expect(remotePub.setVideoQuality).toHaveBeenCalledTimes(1);
    expect(remotePub.setVideoDimensions).toHaveBeenCalledWith({ width: 640, height: 360 });
    expect(remotePub.setVideoFPS).toHaveBeenCalledWith(24);
    expect(publishTrack).toHaveBeenCalledWith(localVideoTrack, jasmine.objectContaining({
      simulcast: true,
      degradationPreference: 'balanced',
    }));
  });

  it('prioritizes frame rate on sustained congestion and restores resolution with headroom', fakeAsync(() => {
    let availableOutgoingBitrate = 11_000_000;
    let degradationPreference: RTCDegradationPreference = 'maintain-framerate';
    const setParameters = jasmine.createSpy('setParameters').and.callFake(async (params: RTCRtpSendParameters) => {
      degradationPreference = params.degradationPreference ?? degradationPreference;
    });
    const track = {
      sender: {
        getStats: async () => new Map([
          ['transport', { type: 'transport', selectedCandidatePairId: 'pair' }],
          ['pair', { type: 'candidate-pair', availableOutgoingBitrate }],
        ]),
        getParameters: () => ({ degradationPreference }),
        setParameters,
      },
    } as unknown as LocalVideoTrack;

    service['watchCameraBandwidth'](track, 8_000_000);
    try {
      tick(4000);
      expect(setParameters).not.toHaveBeenCalled();
      tick(2000);
      expect(degradationPreference).toBe('maintain-resolution');

      availableOutgoingBitrate = 1_500_000;
      tick(2000);
      expect(degradationPreference).toBe('maintain-resolution');
      availableOutgoingBitrate = 9_000_000;
      tick(2000);
      availableOutgoingBitrate = 1_500_000;
      tick(4000);
      expect(degradationPreference).toBe('maintain-framerate');

      availableOutgoingBitrate = 11_000_000;
      tick(6000);
      expect(degradationPreference).toBe('maintain-resolution');
      expect(setParameters).toHaveBeenCalledTimes(3);
    } finally {
      service['cameraAdaptation']?.unsubscribe();
    }
    tick(6000);
    expect(setParameters).toHaveBeenCalledTimes(3);
  }));

  it('recovers microphone capture on OverconstrainedError by clearing stale deviceId', async () => {
    const staleTrack = { kind: 'audio' };
    const setMicrophoneEnabled = jasmine
      .createSpy('setMicrophoneEnabled')
      .and.returnValues(
        Promise.reject(new DOMException('bad device', 'OverconstrainedError')),
        Promise.resolve(),
      );
    const unpublishTrack = jasmine
      .createSpy('unpublishTrack')
      .and.returnValue(Promise.resolve());

    const fakeRoom = {
      options: { audioCaptureDefaults: { deviceId: 'stale-bt-mic' } },
      localParticipant: {
        setMicrophoneEnabled,
        unpublishTrack,
        getTrackPublication: (source: Track.Source) =>
          source === Track.Source.Microphone ? { track: staleTrack, isMuted: true } : undefined,
      },
      startAudio: jasmine.createSpy('startAudio').and.returnValue(Promise.resolve()),
      canPlaybackAudio: true,
      disconnect: jasmine.createSpy('disconnect').and.returnValue(Promise.resolve()),
    };

    (service as unknown as { room: unknown }).room = fakeRoom;

    await service.enableMicrophone(true);

    expect(fakeRoom.options.audioCaptureDefaults.deviceId).toBeUndefined();
    expect(unpublishTrack).toHaveBeenCalledWith(staleTrack, true);
    expect(setMicrophoneEnabled).toHaveBeenCalledTimes(2);
  });

  it('surfaces explicit permission denial error when microphone access is blocked', async () => {
    const fakeRoom = {
      options: {},
      localParticipant: {
        setMicrophoneEnabled: jasmine
          .createSpy('setMicrophoneEnabled')
          .and.returnValue(Promise.reject(new DOMException('denied', 'NotAllowedError'))),
        getTrackPublication: () => undefined,
      },
      disconnect: jasmine.createSpy('disconnect').and.returnValue(Promise.resolve()),
    };

    (service as unknown as { room: unknown }).room = fakeRoom;

    await expectAsync(service.enableMicrophone(true)).toBeRejectedWithError(
      /Microphone permission denied/,
    );
  });

  it('steps down camera resolution cleanly on OverconstrainedError', async () => {
    const setCameraEnabled = jasmine
      .createSpy('setCameraEnabled')
      .and.returnValues(
        Promise.reject(new DOMException('1440p unsupported', 'OverconstrainedError')),
        Promise.resolve(),
      );

    const fakeRoom = {
      options: {},
      localParticipant: {
        setCameraEnabled,
        getTrackPublication: () => undefined,
      },
      disconnect: jasmine.createSpy('disconnect').and.returnValue(Promise.resolve()),
    };

    (service as unknown as { room: unknown }).room = fakeRoom;

    await service.enableCamera(true);
    expect(setCameraEnabled).toHaveBeenCalledTimes(2);
  });
});
