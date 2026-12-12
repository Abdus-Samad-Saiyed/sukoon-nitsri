import { Injectable, OnDestroy } from '@angular/core';
import { BehaviorSubject, Observable, Subject, Subscription, exhaustMap, timer } from 'rxjs';
import {
  Room,
  RoomEvent,
  Track,
  LocalVideoTrack,
  LocalAudioTrack,
  LocalTrack,
  RemoteParticipant,
  RemoteTrack,
  RemoteTrackPublication,
  ConnectionState,
  ConnectionQuality,
  DisconnectReason,
  RoomOptions,
  Participant,
  VideoPreset,
  VideoPresets,
  VideoQuality,
  VideoCaptureOptions,
  createLocalAudioTrack,
} from 'livekit-client';
import {
  VideoQualityPreset,
  VideoQualityState,
  getVideoQualitySpec,
  readSavedVideoQuality,
  saveVideoQuality,
} from './video-call.types';

export interface LiveKitConfig {
  url: string;
  room: string;
  token: string;
}

export interface ParticipantInfo {
  identity: string;
  name: string;
  isSpeaking: boolean;
  isCameraEnabled: boolean;
  isMicrophoneEnabled: boolean;
  isScreenShareEnabled: boolean;
  videoTrack: RemoteTrack | null;
  audioTrack: RemoteTrack | null;
  screenShareTrack: RemoteTrack | null;
}

export type ConnectionStatus = 'disconnected' | 'connecting' | 'connected' | 'reconnecting' | 'failed';

@Injectable({
  providedIn: 'root',
})
export class LiveKitService implements OnDestroy {
  private room: Room | null = null;
  private destroy$ = new Subject<void>();

  private connectionStatusSubject = new BehaviorSubject<ConnectionStatus>('disconnected');
  private localVideoTrackSubject = new BehaviorSubject<LocalVideoTrack | null>(null);
  private localAudioTrackSubject = new BehaviorSubject<LocalAudioTrack | null>(null);
  private localScreenShareTrackSubject = new BehaviorSubject<LocalTrack | null>(null);
  private participantsSubject = new BehaviorSubject<Map<string, ParticipantInfo>>(new Map());
  private isCameraEnabledSubject = new BehaviorSubject<boolean>(false);
  private isMicrophoneEnabledSubject = new BehaviorSubject<boolean>(false);
  private isScreenShareEnabledSubject = new BehaviorSubject<boolean>(false);
  private errorSubject = new Subject<string>();
  private removedByServerSubject = new Subject<void>();
  private audioPlaybackBlockedSubject = new BehaviorSubject<boolean>(false);
  private videoQualitySubject = new BehaviorSubject<VideoQualityState>({
    selected: readSavedVideoQuality(),
    effective: this.resolveInitialEffective(readSavedVideoQuality()),
  });

  // Suppress duplicate RoomEvent.MediaDevicesError notifications while an
  // explicit toggle/fallback sequence handles the operation directly.
  private isTogglingScreenShare = false;
  private isTogglingMicrophone = false;
  private isTogglingCamera = false;
  private activeCameraDeviceId: string | undefined;
  private cameraAdaptation?: Subscription;
  private visibilityHandler: (() => void) | null = null;

  public connectionStatus$: Observable<ConnectionStatus> = this.connectionStatusSubject.asObservable();
  public localVideoTrack$: Observable<LocalVideoTrack | null> = this.localVideoTrackSubject.asObservable();
  public localAudioTrack$: Observable<LocalAudioTrack | null> = this.localAudioTrackSubject.asObservable();
  public localScreenShareTrack$: Observable<LocalTrack | null> = this.localScreenShareTrackSubject.asObservable();
  public participants$: Observable<Map<string, ParticipantInfo>> = this.participantsSubject.asObservable();
  public isCameraEnabled$: Observable<boolean> = this.isCameraEnabledSubject.asObservable();
  public isMicrophoneEnabled$: Observable<boolean> = this.isMicrophoneEnabledSubject.asObservable();
  public isScreenShareEnabled$: Observable<boolean> = this.isScreenShareEnabledSubject.asObservable();
  public error$: Observable<string> = this.errorSubject.asObservable();
  public removedByServer$: Observable<void> = this.removedByServerSubject.asObservable();
  public audioPlaybackBlocked$: Observable<boolean> = this.audioPlaybackBlockedSubject.asObservable();
  public videoQuality$: Observable<VideoQualityState> = this.videoQualitySubject.asObservable();

  private resolveInitialEffective(
    preset: VideoQualityPreset,
  ): Exclude<VideoQualityPreset, 'auto'> {
    if (preset !== 'auto') return preset;
    return this.detectInitialAutoTier();
  }

  private detectInitialAutoTier(): Exclude<VideoQualityPreset, 'auto'> {
    const conn = (navigator as Navigator & {
      connection?: { saveData?: boolean; effectiveType?: string; downlink?: number };
    }).connection;
    if (conn?.saveData || conn?.effectiveType === 'slow-2g' || conn?.effectiveType === '2g') {
      return '180p';
    }
    if (conn?.effectiveType === '3g' || (typeof conn?.downlink === 'number' && conn.downlink < 1.5)) {
      return '360p';
    }
    return '1080p60';
  }

  private isBlurActive(): boolean {
    const pub = this.room?.localParticipant.getTrackPublication(Track.Source.Camera);
    return !!(pub?.track as LocalVideoTrack | undefined)?.getProcessor();
  }

  private buildVideoCaptureOptions(
    tier: Exclude<VideoQualityPreset, 'auto'>,
    deviceId?: string,
  ): VideoCaptureOptions {
    const spec = getVideoQualitySpec(tier);
    const normalizedCam = this.normalizeDeviceId(deviceId ?? this.activeCameraDeviceId);
    return {
      resolution: {
        width: spec.width,
        height: spec.height,
        frameRate: spec.frameRate,
      },
      ...(normalizedCam ? { deviceId: normalizedCam } : { facingMode: 'user' as const }),
    };
  }

  private describeMediaFailure(
    error: unknown,
    kind: 'microphone' | 'camera',
    fallback: string,
  ): string {
    if (!(error instanceof Error)) return fallback;
    const label = kind === 'microphone' ? 'Microphone' : 'Camera';
    switch (error.name) {
      case 'NotAllowedError':
      case 'PermissionDeniedError':
        return `${label} permission denied. Allow access in browser settings and retry.`;
      case 'NotFoundError':
      case 'DevicesNotFoundError':
        return `No ${kind} device was detected.`;
      case 'NotReadableError':
      case 'TrackStartError':
      case 'AbortError':
        return `${label} is busy or unavailable in another app.`;
      case 'OverconstrainedError':
        return `${label} does not support the requested settings.`;
      default:
        return error.message || fallback;
    }
  }

  private normalizeDeviceId(deviceId?: string): string | undefined {
    if (!deviceId || deviceId === 'default' || deviceId === 'communications') {
      return undefined;
    }
    return deviceId;
  }

  async connect(
    config: LiveKitConfig,
    options?: Partial<RoomOptions>,
    deviceIds?: { camera?: string; microphone?: string }
  ): Promise<void> {
    if (this.room) {
      await this.disconnect();
    }

    this.connectionStatusSubject.next('connecting');

    try {
      const normalizedCamera = this.normalizeDeviceId(deviceIds?.camera);
      const normalizedMic = this.normalizeDeviceId(deviceIds?.microphone);
      this.activeCameraDeviceId = normalizedCamera;
      const savedPreset = readSavedVideoQuality();
      const initialTier = this.resolveInitialEffective(savedPreset);
      this.videoQualitySubject.next({ selected: savedPreset, effective: initialTier });
      const roomOptions: RoomOptions = {
        adaptiveStream: false,
        dynacast: true,
        disconnectOnPageLeave: false, // Don't auto-disconnect, let our beforeunload handler manage it
        publishDefaults: {
          // VP8 + simulcast rather than VP9/SVC: VP9 support is uneven on
          // Safari/iOS (black or frozen remote video), and with SVC a single
          // weak participant drags quality down for the whole room. Simulcast
          // lets the SFU pick a layer per receiver instead.
          videoCodec: 'vp8',
          simulcast: true,
          degradationPreference: 'balanced',
          videoEncoding: {
            maxBitrate: 8_000_000,
            maxFramerate: 60,
          },
          videoSimulcastLayers: [
            new VideoPreset(640, 360, 450_000, 24),
            new VideoPreset(1280, 720, 1_700_000, 30),
          ],
        },
        videoCaptureDefaults: this.buildVideoCaptureOptions(initialTier, normalizedCamera),
        audioCaptureDefaults: {
          echoCancellation: true,
          noiseSuppression: true,
          autoGainControl: true,
          ...(normalizedMic ? { deviceId: normalizedMic } : {}),
        },
        ...options,
      };

      this.room = new Room(roomOptions);
      this.setupRoomEventListeners();
      this.installVisibilityListener();

      await this.room.connect(config.url, config.token, {
        autoSubscribe: true,
      });
      await this.tryStartAudio();
      this.applyRemoteVideoQuality(initialTier);

      this.connectionStatusSubject.next('connected');
      this.updateParticipants();
    } catch (error) {
      this.connectionStatusSubject.next('failed');
      this.errorSubject.next(error instanceof Error ? error.message : 'Failed to connect to room');
      throw error;
    }
  }

  private setupRoomEventListeners(): void {
    if (!this.room) return;

    this.room.on(RoomEvent.ConnectionStateChanged, (state: ConnectionState) => {
      switch (state) {
        case ConnectionState.Connected:
          this.connectionStatusSubject.next('connected');
          break;
        case ConnectionState.Reconnecting:
          this.connectionStatusSubject.next('reconnecting');
          break;
        case ConnectionState.Disconnected:
          this.connectionStatusSubject.next('disconnected');
          break;
      }
    });

    this.room.on(RoomEvent.Disconnected, (reason?: DisconnectReason) => {
      this.connectionStatusSubject.next('disconnected');
      // PARTICIPANT_REMOVED / ROOM_DELETED mean the server ended our
      // participation deliberately (e.g. the practitioner closed the
      // consultation). Signal the UI to tear the call down instead of showing
      // a stuck "disconnected" state.
      if (
        reason === DisconnectReason.PARTICIPANT_REMOVED ||
        reason === DisconnectReason.ROOM_DELETED
      ) {
        this.removedByServerSubject.next();
      }
      this.cleanup();
    });

    this.room.on(RoomEvent.ParticipantConnected, (_participant: RemoteParticipant) => {
      this.updateParticipants();
    });

    this.room.on(RoomEvent.ParticipantDisconnected, (_participant: RemoteParticipant) => {
      this.updateParticipants();
    });

    this.room.on(RoomEvent.TrackSubscribed, (_track: RemoteTrack, publication: RemoteTrackPublication) => {
      if (publication.kind === Track.Kind.Video && publication.source === Track.Source.Camera) {
        this.applyRemotePublicationQuality(publication, this.videoQualitySubject.value.effective);
      }
      this.updateParticipants();
    });

    this.room.on(RoomEvent.ConnectionQualityChanged, (quality: ConnectionQuality, participant: Participant) => {
      if (this.videoQualitySubject.value.selected !== 'auto') return;
      if (!participant.isLocal && this.room && this.room.remoteParticipants.size > 1) return;
      const nextTier = this.mapConnectionQualityToTier(quality);
      if (nextTier !== this.videoQualitySubject.value.effective) {
        void this.applyVideoTier(nextTier, 'auto');
      }
    });

    this.room.on(RoomEvent.TrackUnsubscribed, (_track: RemoteTrack, _publication: RemoteTrackPublication, _participant: RemoteParticipant) => {
      this.updateParticipants();
    });

    // Covers the case where the remote publisher explicitly unpublishes a track
    // (e.g. stopping screen share) without the subscriber-side unsubscribe
    // firing immediately — without this, the stale screen-share tile would
    // remain on the remote side.
    this.room.on(RoomEvent.TrackUnpublished, (_publication: RemoteTrackPublication, _participant: RemoteParticipant) => {
      this.updateParticipants();
    });

    // A track can be muted/unmuted by the participant themselves OR forced by a
    // moderator server-side (e.g. a practitioner muting a patient to stop echo).
    // In both cases refresh: our own local state when it's our track, and the
    // remote participant tiles otherwise.
    const onMuteChanged = (_publication: unknown, participant: Participant) => {
      if (participant.isLocal) {
        this.updateLocalTrackStates();
      }
      this.updateParticipants();
    };
    this.room.on(RoomEvent.TrackMuted, onMuteChanged);
    this.room.on(RoomEvent.TrackUnmuted, onMuteChanged);

    this.room.on(RoomEvent.ActiveSpeakersChanged, (_speakers: Participant[]) => {
      this.updateParticipants();
    });

    this.room.on(RoomEvent.LocalTrackPublished, () => {
      this.updateLocalTrackStates();
    });

    this.room.on(RoomEvent.LocalTrackUnpublished, () => {
      this.updateLocalTrackStates();
    });

    this.room.on(RoomEvent.AudioPlaybackStatusChanged, () => {
      this.audioPlaybackBlockedSubject.next(!(this.room?.canPlaybackAudio ?? true));
    });

    this.room.on(RoomEvent.MediaDevicesError, (error: Error) => {
      // Explicit toggles handle errors and step-down retries directly.
      if (this.isTogglingScreenShare || this.isTogglingMicrophone || this.isTogglingCamera) {
        return;
      }
      this.errorSubject.next(`Media device error: ${error.message}`);
    });
  }

  private updateParticipants(): void {
    if (!this.room) return;

    const participants = new Map<string, ParticipantInfo>();

    for (const participant of this.room.remoteParticipants.values()) {
      const videoPublication = participant.getTrackPublication(Track.Source.Camera);
      const audioPublication = participant.getTrackPublication(Track.Source.Microphone);
      const screenSharePublication = participant.getTrackPublication(Track.Source.ScreenShare);

      // Only consider a screen-share active when there is a live subscribed
      // track AND it's not muted. After an unpublish, LiveKit may briefly
      // return a stale publication whose `.track` has already been cleared —
      // falling back to `isSubscribed` alone would keep the tile visible.
      const screenShareTrack = screenSharePublication?.track ?? null;
      const isScreenShareActive =
        !!screenShareTrack &&
        !!screenSharePublication?.isSubscribed &&
        !screenSharePublication.isMuted;

      participants.set(participant.identity, {
        identity: participant.identity,
        name: participant.name || participant.identity,
        isSpeaking: participant.isSpeaking,
        // A track's muted state is carried by the publication itself and is
        // independent of subscription (LiveKit may unsubscribe a muted track to
        // save bandwidth). Treat "enabled" as: the publication exists and is not
        // muted — so a self-mute or a moderator mute both flip the indicator.
        isCameraEnabled: !!videoPublication && !videoPublication.isMuted,
        isMicrophoneEnabled: !!audioPublication && !audioPublication.isMuted,
        isScreenShareEnabled: isScreenShareActive,
        videoTrack: videoPublication?.track || null,
        audioTrack: audioPublication?.track || null,
        screenShareTrack: isScreenShareActive ? screenShareTrack : null,
      });
    }

    this.participantsSubject.next(participants);
  }

  private updateLocalTrackStates(): void {
    if (!this.room?.localParticipant) return;

    const cameraPublication = this.room.localParticipant.getTrackPublication(Track.Source.Camera);
    const microphonePublication = this.room.localParticipant.getTrackPublication(Track.Source.Microphone);
    const screenSharePublication = this.room.localParticipant.getTrackPublication(Track.Source.ScreenShare);

    this.isCameraEnabledSubject.next(!!cameraPublication?.track && !cameraPublication.isMuted);
    this.isMicrophoneEnabledSubject.next(!!microphonePublication?.track && !microphonePublication.isMuted);
    this.isScreenShareEnabledSubject.next(!!screenSharePublication?.track);

    if (cameraPublication?.track) {
      this.localVideoTrackSubject.next(cameraPublication.track as LocalVideoTrack);
    } else {
      this.localVideoTrackSubject.next(null);
    }

    if (microphonePublication?.track) {
      this.localAudioTrackSubject.next(microphonePublication.track as LocalAudioTrack);
    } else {
      this.localAudioTrackSubject.next(null);
    }

    if (screenSharePublication?.track) {
      this.localScreenShareTrackSubject.next(screenSharePublication.track as LocalTrack);
    } else {
      this.localScreenShareTrackSubject.next(null);
    }
  }

  async enableCamera(enable: boolean = true): Promise<void> {
    if (!this.room?.localParticipant) {
      this.errorSubject.next('Not connected to room');
      return;
    }

    this.isTogglingCamera = true;
    try {
      const singleLayer = this.videoQualitySubject.value.selected === '1440p60' && !this.isBlurActive();
      await this.room.localParticipant.setCameraEnabled(enable, undefined, {
        simulcast: !singleLayer,
        degradationPreference: singleLayer ? 'maintain-framerate' : 'balanced',
      });
      this.updateLocalTrackStates();
      if (enable) {
        await this.applyLocalVideoQuality(this.videoQualitySubject.value.effective, false);
      } else {
        this.cameraAdaptation?.unsubscribe();
      }
    } catch (error) {
      if (
        enable &&
        error instanceof Error &&
        (error.name === 'OverconstrainedError' ||
          error.name === 'NotFoundError' ||
          error.name === 'NotReadableError' ||
          error.name === 'AbortError')
      ) {
        const fallbackTiers: Exclude<VideoQualityPreset, 'auto'>[] = ['1080p60', '720p30', '360p'];
        if (error.name === 'OverconstrainedError' || error.name === 'NotFoundError') {
          this.activeCameraDeviceId = undefined;
        }
        for (const tier of fallbackTiers) {
          try {
            const captureOpts = this.buildVideoCaptureOptions(tier, this.activeCameraDeviceId);
            if (this.room.options) {
              this.room.options.videoCaptureDefaults = captureOpts;
            }
            await this.room.localParticipant.setCameraEnabled(true, captureOpts);
            this.videoQualitySubject.next({
              selected: this.videoQualitySubject.value.selected,
              effective: tier,
            });
            this.updateLocalTrackStates();
            return;
          } catch {
            // Try next lower capture preset
          }
        }
      }
      const message = this.describeMediaFailure(error, 'camera', 'Failed to toggle camera');
      throw new Error(message);
    } finally {
      this.isTogglingCamera = false;
    }
  }

  private async tryStartAudio(): Promise<void> {
    if (!this.room) return;
    try {
      await this.room.startAudio?.();
    } catch {
      // Blocked until explicit user gesture; AudioPlaybackStatusChanged / UI banner handles unlock.
    }
    this.audioPlaybackBlockedSubject.next(!(this.room?.canPlaybackAudio ?? true));
  }

  async startAudio(): Promise<void> {
    await this.tryStartAudio();
  }

  async enableMicrophone(enable: boolean = true): Promise<void> {
    if (!this.room?.localParticipant) {
      this.errorSubject.next('Not connected to room');
      return;
    }

    this.isTogglingMicrophone = true;
    try {
      await this.room.localParticipant.setMicrophoneEnabled(enable);
      if (enable) {
        await this.tryStartAudio();
      }
      this.updateLocalTrackStates();
    } catch (error) {
      if (
        enable &&
        error instanceof Error &&
        (error.name === 'OverconstrainedError' ||
          error.name === 'NotFoundError' ||
          error.name === 'NotReadableError' ||
          error.name === 'AbortError')
      ) {
        try {
          if (this.room.options?.audioCaptureDefaults) {
            delete this.room.options.audioCaptureDefaults.deviceId;
          }
          const existingMic = this.room.localParticipant.getTrackPublication(Track.Source.Microphone);
          if (existingMic?.track) {
            try {
              await this.room.localParticipant.unpublishTrack(existingMic.track, true);
            } catch {
              // Ignore unpublish error for dead tracks
            }
          }
          if (error.name === 'NotReadableError' || error.name === 'AbortError') {
            await new Promise(resolve => setTimeout(resolve, 220));
          }
          try {
            await this.room.localParticipant.setMicrophoneEnabled(true, {
              echoCancellation: true,
              noiseSuppression: true,
              autoGainControl: true,
            });
          } catch {
            try {
              const localAudio = await createLocalAudioTrack({
                echoCancellation: true,
                noiseSuppression: true,
                autoGainControl: true,
              });
              await this.room.localParticipant.publishTrack(localAudio, {
                source: Track.Source.Microphone,
              });
            } catch {
              const stream = await navigator.mediaDevices.getUserMedia({ audio: true });
              const audioTrack = new LocalAudioTrack(stream.getAudioTracks()[0], undefined, false);
              await this.room.localParticipant.publishTrack(audioTrack, {
                source: Track.Source.Microphone,
              });
            }
          }
          await this.tryStartAudio();
          this.updateLocalTrackStates();
          return;
        } catch (fallbackError) {
          throw new Error(
            this.describeMediaFailure(fallbackError, 'microphone', 'Failed to toggle microphone'),
          );
        }
      }
      throw new Error(this.describeMediaFailure(error, 'microphone', 'Failed to toggle microphone'));
    } finally {
      this.isTogglingMicrophone = false;
    }
  }

  async toggleCamera(): Promise<void> {
    await this.enableCamera(!this.isCameraEnabledSubject.value);
  }

  async toggleMicrophone(): Promise<void> {
    await this.enableMicrophone(!this.isMicrophoneEnabledSubject.value);
  }

  async startScreenShare(): Promise<void> {
    if (!this.room?.localParticipant) {
      this.errorSubject.next('Not connected to room');
      return;
    }

    this.isTogglingScreenShare = true;
    try {
      await this.room.localParticipant.setScreenShareEnabled(true);
      this.isScreenShareEnabledSubject.next(true);
    } catch (error) {
      // Cancelling or denying the browser screen-share picker throws
      // NotAllowedError/AbortError. That is expected user behaviour, not a
      // failure, so treat it as a no-op. Any other error is re-thrown and
      // reported once by the component.
      if (this.isScreenShareCancellation(error)) {
        return;
      }
      throw error;
    } finally {
      this.isTogglingScreenShare = false;
    }
  }

  async stopScreenShare(): Promise<void> {
    if (!this.room?.localParticipant) {
      this.errorSubject.next('Not connected to room');
      return;
    }

    try {
      await this.room.localParticipant.setScreenShareEnabled(false);
      this.isScreenShareEnabledSubject.next(false);
    } catch (error) {
      this.errorSubject.next(error instanceof Error ? error.message : 'Failed to stop screen share');
      throw error;
    }
  }

  async toggleScreenShare(): Promise<void> {
    if (this.isScreenShareEnabledSubject.value) {
      await this.stopScreenShare();
    } else {
      await this.startScreenShare();
    }
  }

  /**
   * A cancelled or denied screen-share picker is reported by browsers as a
   * DOMException named "NotAllowedError" (Chrome, Firefox, Safari) or, in some
   * cases, "AbortError". Both mean the user opted out rather than something
   * going wrong, so callers treat it as a no-op instead of an error.
   */
  private isScreenShareCancellation(error: unknown): boolean {
    return (
      error instanceof Error &&
      (error.name === 'NotAllowedError' || error.name === 'AbortError')
    );
  }

  async switchCamera(deviceId: string): Promise<void> {
    if (!this.room) return;
    this.activeCameraDeviceId = this.normalizeDeviceId(deviceId);
    if (this.room.options) {
      this.room.options.videoCaptureDefaults = this.buildVideoCaptureOptions(
        this.videoQualitySubject.value.effective,
        this.activeCameraDeviceId,
      );
    }
    await this.room.switchActiveDevice('videoinput', deviceId);
  }

  async setVideoQuality(preset: VideoQualityPreset): Promise<void> {
    saveVideoQuality(preset);
    const tier = this.resolveInitialEffective(preset);
    await this.applyVideoTier(tier, preset);
  }

  private mapConnectionQualityToTier(
    quality: ConnectionQuality,
  ): Exclude<VideoQualityPreset, 'auto'> {
    switch (quality) {
      case ConnectionQuality.Excellent:
        return this.isBlurActive() ? '720p30' : '1440p60';
      case ConnectionQuality.Good:
        return this.isBlurActive() ? '720p30' : '1080p60';
      case ConnectionQuality.Poor:
        return '360p';
      case ConnectionQuality.Lost:
        return '180p';
      default:
        return '720p30';
    }
  }

  private async applyVideoTier(
    tier: Exclude<VideoQualityPreset, 'auto'>,
    selected: VideoQualityPreset,
  ): Promise<void> {
    this.videoQualitySubject.next({ selected, effective: tier });
    if (!this.room) return;
    this.applyRemoteVideoQuality(tier);
    await this.applyLocalVideoQuality(tier, true);
  }

  private applyRemoteVideoQuality(tier: Exclude<VideoQualityPreset, 'auto'>): void {
    if (!this.room) return;
    for (const participant of this.room.remoteParticipants.values()) {
      for (const pub of participant.trackPublications.values()) {
        if (pub instanceof RemoteTrackPublication && pub.kind === Track.Kind.Video && pub.source === Track.Source.Camera) {
          this.applyRemotePublicationQuality(pub, tier);
        }
      }
    }
  }

  private applyRemotePublicationQuality(
    pub: RemoteTrackPublication,
    tier: Exclude<VideoQualityPreset, 'auto'>,
  ): void {
    const spec = getVideoQualitySpec(tier);
    if (tier === '1440p60') {
      // The SDK clears the quality setting when dimensions are set.
      pub.setVideoQuality(VideoQuality.HIGH);
    } else {
      pub.setVideoDimensions({ width: spec.width, height: spec.height });
    }
    pub.setVideoFPS(spec.frameRate);
  }

  private async applyLocalVideoQuality(
    tier: Exclude<VideoQualityPreset, 'auto'>,
    restartIfActive: boolean,
  ): Promise<void> {
    if (!this.room?.localParticipant) return;
    const effectiveCaptureTier: Exclude<VideoQualityPreset, 'auto'> =
      this.isBlurActive() && (tier === '1440p60' || tier === '1080p60') ? '720p30' : tier;
    this.cameraAdaptation?.unsubscribe();
    const captureOpts = this.buildVideoCaptureOptions(effectiveCaptureTier, this.activeCameraDeviceId);
    if (this.room.options) {
      this.room.options.videoCaptureDefaults = captureOpts;
    }
    const cameraPub = this.room.localParticipant.getTrackPublication(Track.Source.Camera);
    const track = cameraPub?.track as LocalVideoTrack | undefined;
    if (!track || track.isMuted) return;

    const spec = getVideoQualitySpec(effectiveCaptureTier);
    if (restartIfActive) {
      try {
        await track.restartTrack(captureOpts);
      } catch {
        // Ignore restart failure if device only supports fallback constraints
      }
    }
    const simulcast = this.videoQualitySubject.value.selected !== '1440p60' ||
      effectiveCaptureTier !== '1440p60';
    if (cameraPub?.options?.simulcast !== simulcast) {
      // Explicit 1440p uses one encoder so lower layers don't compete with it.
      // Let the encoder lower resolution under congestion and restore it as bandwidth recovers.
      const participant = this.room.localParticipant;
      await participant.unpublishTrack(track, false);
      await participant.publishTrack(track, {
        ...cameraPub?.options,
        simulcast,
        degradationPreference: simulcast ? 'balanced' : 'maintain-framerate',
        videoEncoding: { maxBitrate: spec.maxBitrate, maxFramerate: spec.frameRate },
      });
    }
    await this.capSenderBitrate(track, spec.maxBitrate, spec.frameRate);
    if (!simulcast && this.room?.localParticipant.getTrackPublication(Track.Source.Camera)?.track === track) {
      this.watchCameraBandwidth(track, spec.maxBitrate);
    }
  }

  private watchCameraBandwidth(track: LocalVideoTrack, maxBitrate: number): void {
    this.cameraAdaptation?.unsubscribe();
    if (!track.sender) return;

    let consecutiveSamples = 0;
    let previousSender = track.sender;
    const adaptation = timer(2000, 2000).pipe(exhaustMap(async () => {
      const sender = track.sender;
      if (!sender || track.isMuted) {
        consecutiveSamples = 0;
        return;
      }
      if (sender !== previousSender) {
        previousSender = sender;
        consecutiveSamples = 0;
      }
      try {
        const stats = await sender.getStats();
        if (adaptation.closed || track.sender !== sender || track.isMuted) return;
        let selectedPairId: string | undefined;
        stats.forEach((item: RTCTransportStats) => {
          if (item.type === 'transport') selectedPairId = item.selectedCandidatePairId;
        });
        let bitrate: number | undefined;
        stats.forEach((item: RTCIceCandidatePairStats, id) => {
          if (id === selectedPairId && item.type === 'candidate-pair') bitrate = item.availableOutgoingBitrate;
        });
        const params = sender.getParameters();
        const preservingResolution = params.degradationPreference === 'maintain-resolution';
        // Reserve headroom for audio and WebRTC overhead, and avoid switching on a single sample.
        const canSwitch = preservingResolution
          ? bitrate !== undefined && bitrate <= maxBitrate
          : bitrate !== undefined && bitrate >= maxBitrate * 1.25;
        if (!canSwitch) {
          consecutiveSamples = 0;
          return;
        }
        if (++consecutiveSamples < (preservingResolution ? 2 : 3)) return;
        consecutiveSamples = 0;
        params.degradationPreference = preservingResolution ? 'maintain-framerate' : 'maintain-resolution';
        await sender.setParameters(params);
      } catch {
        // Browsers without these WebRTC stats keep the smoother default.
        consecutiveSamples = 0;
      }
    })).subscribe();
    this.cameraAdaptation = adaptation;
  }

  private async capSenderBitrate(
    track: LocalVideoTrack,
    maxBitrate: number,
    maxFramerate: number,
  ): Promise<void> {
    const sender = track.sender;
    if (!sender) return;
    try {
      const params = sender.getParameters();
      if (!params.encodings?.length) return;
      for (const enc of params.encodings) {
        if (enc.rid === 'q') {
          enc.maxBitrate = Math.min(maxBitrate, VideoPresets.h360.encoding.maxBitrate);
          enc.maxFramerate = Math.min(maxFramerate, 24);
        } else if (enc.rid === 'h') {
          enc.maxBitrate = Math.min(maxBitrate, VideoPresets.h720.encoding.maxBitrate);
          enc.maxFramerate = Math.min(maxFramerate, 30);
        } else {
          enc.maxBitrate = maxBitrate;
          enc.maxFramerate = maxFramerate;
        }
      }
      await sender.setParameters(params);
    } catch {
      // Browser may refuse dynamic parameter changes on some devices
    }
  }

  private installVisibilityListener(): void {
    this.removeVisibilityListener();
    if (typeof document === 'undefined') return;
    this.visibilityHandler = () => {
      if (!this.room) return;
      const visible = document.visibilityState !== 'hidden';
      for (const participant of this.room.remoteParticipants.values()) {
        for (const pub of participant.trackPublications.values()) {
          if (pub instanceof RemoteTrackPublication && pub.kind === Track.Kind.Video) {
            pub.setEnabled(visible);
          }
        }
      }
    };
    document.addEventListener('visibilitychange', this.visibilityHandler);
  }

  private removeVisibilityListener(): void {
    if (this.visibilityHandler && typeof document !== 'undefined') {
      document.removeEventListener('visibilitychange', this.visibilityHandler);
    }
    this.visibilityHandler = null;
  }

  async switchMicrophone(deviceId: string): Promise<void> {
    if (!this.room) return;
    await this.room.switchActiveDevice('audioinput', deviceId);
  }

  async switchSpeaker(deviceId: string): Promise<void> {
    if (!this.room) return;
    // Safari has no setSinkId, and LiveKit throws instead of ignoring the call.
    // Output routing is left to the OS there, so treat it as a no-op.
    if (typeof HTMLMediaElement.prototype.setSinkId !== 'function') return;
    await this.room.switchActiveDevice('audiooutput', deviceId);
  }

  async supportsBackgroundBlur(): Promise<boolean> {
    const { supportsBackgroundProcessors } = await import('@livekit/track-processors');
    return supportsBackgroundProcessors();
  }

  async setBackgroundBlur(enabled: boolean): Promise<void> {
    const cameraPublication = this.room?.localParticipant.getTrackPublication(Track.Source.Camera);
    const cameraTrack = cameraPublication?.track as LocalVideoTrack | undefined;
    if (!cameraTrack) {
      throw new Error('Camera must be enabled to change the background blur');
    }

    if (!enabled) {
      if (cameraTrack.getProcessor()) {
        await cameraTrack.stopProcessor();
        await this.applyLocalVideoQuality(this.videoQualitySubject.value.effective, true);
      }
      return;
    }

    const { BackgroundProcessor, supportsBackgroundProcessors } =
      await import('@livekit/track-processors');
    if (!supportsBackgroundProcessors()) {
      throw new Error('Background blur is not supported by this browser');
    }

    const processor = BackgroundProcessor({ mode: 'background-blur', blurRadius: 12 });
    try {
      await cameraTrack.setProcessor(processor, true);
      if (
        this.videoQualitySubject.value.effective === '1440p60' ||
        this.videoQualitySubject.value.effective === '1080p60'
      ) {
        await this.applyLocalVideoQuality('720p30', true);
      }
    } catch (error) {
      await processor.destroy();
      throw error;
    }
  }

  async disconnect(): Promise<void> {
    if (this.room) {
      console.log('[LiveKitService] disconnect() called - disconnecting room');
      await this.room.disconnect();
      this.cleanup();
    }
  }

  private cleanup(): void {
    this.cameraAdaptation?.unsubscribe();
    this.removeVisibilityListener();
    this.localVideoTrackSubject.next(null);
    this.localAudioTrackSubject.next(null);
    this.localScreenShareTrackSubject.next(null);
    this.participantsSubject.next(new Map());
    this.isCameraEnabledSubject.next(false);
    this.isMicrophoneEnabledSubject.next(false);
    this.isScreenShareEnabledSubject.next(false);
    this.audioPlaybackBlockedSubject.next(false);
    this.room = null;
  }

  isConnected(): boolean {
    return this.connectionStatusSubject.value === 'connected';
  }

  ngOnDestroy(): void {
    this.destroy$.next();
    this.destroy$.complete();
    this.disconnect();
  }
}
