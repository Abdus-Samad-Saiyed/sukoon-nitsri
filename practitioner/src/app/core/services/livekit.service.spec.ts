import { TestBed } from '@angular/core/testing';
import { RemoteTrackPublication, Track, VideoQuality } from 'livekit-client';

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
      setPublishingQuality: jasmine.createSpy('setPublishingQuality'),
      restartTrack: jasmine.createSpy('restartTrack').and.returnValue(Promise.resolve()),
      sender: null,
    };

    const fakeRoom = {
      options: {},
      remoteParticipants: new Map([
        ['peer-1', { trackPublications: new Map([['cam', remotePub]]) }],
      ]),
      localParticipant: {
        getTrackPublication: (source: Track.Source) =>
          source === Track.Source.Camera ? { track: localVideoTrack } : undefined,
      },
      disconnect: jasmine.createSpy('disconnect').and.returnValue(Promise.resolve()),
    };

    (service as unknown as { room: unknown }).room = fakeRoom;

    await service.setVideoQuality('1440p60');
    expect(localStorage.getItem(VIDEO_QUALITY_STORAGE_KEY)).toBe('1440p60');
    expect(remotePub.setVideoQuality).toHaveBeenCalledWith(VideoQuality.HIGH);
    expect(remotePub.setVideoDimensions).toHaveBeenCalledWith({ width: 2560, height: 1440 });
    expect(remotePub.setVideoFPS).toHaveBeenCalledWith(60);
    expect(localVideoTrack.setPublishingQuality).toHaveBeenCalledWith(VideoQuality.HIGH);
    expect(localVideoTrack.restartTrack).toHaveBeenCalled();

    await service.setVideoQuality('360p');
    expect(localStorage.getItem(VIDEO_QUALITY_STORAGE_KEY)).toBe('360p');
    expect(remotePub.setVideoQuality).toHaveBeenCalledWith(VideoQuality.LOW);
    expect(remotePub.setVideoDimensions).toHaveBeenCalledWith({ width: 640, height: 360 });
    expect(remotePub.setVideoFPS).toHaveBeenCalledWith(24);
    expect(localVideoTrack.setPublishingQuality).toHaveBeenCalledWith(VideoQuality.LOW);
  });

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
