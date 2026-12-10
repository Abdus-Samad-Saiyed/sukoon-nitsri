import { Observable } from 'rxjs';

export type VideoProvider = 'livekit' | 'mediasoup';

export interface VideoCallConfig {
  provider: VideoProvider;
  url: string;
  token: string;
  room: string;
  identity?: string;
  displayName?: string;
  /**
   * Follow-up behind the call, as resolved server-side by the join endpoint.
   * Null when the consultation does not let this user in: never link to it in
   * that case, it would answer 404.
   */
  consultation_id?: number | null;
}

export type ConnectionStatus =
  | 'disconnected'
  | 'connecting'
  | 'connected'
  | 'reconnecting'
  | 'failed';

/**
 * A media track that knows how to bind itself to a media element.
 *
 * LiveKit's `adaptiveStream` decides whether to send video at all by observing
 * the elements a track has been attached to through its own `attach()`/
 * `detach()` API. Assigning `element.srcObject` by hand bypasses that
 * bookkeeping, so LiveKit sees no visible element, concludes nobody is watching
 * and stops or degrades the stream — the call freezes. Providers therefore
 * expose attach/detach rather than a raw track, and callers must use them.
 *
 * `mediaStreamTrack` stays available for consumers that genuinely need the raw
 * track (e.g. audio analysis), but must not be used to render video.
 */
export interface AttachableTrack {
  readonly mediaStreamTrack: MediaStreamTrack;
  attach(element: HTMLMediaElement): void;
  detach(element?: HTMLMediaElement): void;
}

/**
 * Wraps a raw MediaStreamTrack for providers that have no attach API of their
 * own (mediasoup). Mirrors LiveKit's attach/detach semantics so the UI can
 * treat every provider identically.
 */
export function toAttachableTrack(track: MediaStreamTrack): AttachableTrack {
  return {
    mediaStreamTrack: track,
    attach(element: HTMLMediaElement): void {
      const current = element.srcObject;
      // Re-assigning an identical stream restarts playback and makes the
      // element flicker, so only touch srcObject when the track really changed.
      if (current instanceof MediaStream && current.getTracks().includes(track)) {
        return;
      }
      element.srcObject = new MediaStream([track]);
    },
    detach(element?: HTMLMediaElement): void {
      if (element) {
        element.srcObject = null;
      }
    },
  };
}

export interface ParticipantInfo {
  identity: string;
  name: string;
  isSpeaking: boolean;
  isCameraEnabled: boolean;
  isMicrophoneEnabled: boolean;
  isScreenShareEnabled: boolean;
  videoTrack: AttachableTrack | null;
  audioTrack: AttachableTrack | null;
  screenShareTrack: AttachableTrack | null;
}

export interface VideoCallDeviceIds {
  camera?: string;
  microphone?: string;
}

export type VideoQualityPreset =
  | 'auto'
  | '1440p60'
  | '1080p60'
  | '720p30'
  | '360p'
  | '180p';

export interface VideoQualitySpec {
  id: VideoQualityPreset;
  label: string;
  shortLabel: string;
  width: number;
  height: number;
  frameRate: number;
  maxBitrate: number;
  subscriberQuality: 'low' | 'medium' | 'high';
}

export interface VideoQualityState {
  selected: VideoQualityPreset;
  effective: Exclude<VideoQualityPreset, 'auto'>;
}

export const VIDEO_QUALITY_STORAGE_KEY = 'sukoon_video_quality';

export const VIDEO_QUALITY_PRESETS: readonly VideoQualitySpec[] = [
  {
    id: 'auto',
    label: 'Auto (Recommended)',
    shortLabel: 'Auto',
    width: 2560,
    height: 1440,
    frameRate: 60,
    maxBitrate: 8_000_000,
    subscriberQuality: 'high',
  },
  {
    id: '1440p60',
    label: '1440p60 (2K HD)',
    shortLabel: '1440p60',
    width: 2560,
    height: 1440,
    frameRate: 60,
    maxBitrate: 8_000_000,
    subscriberQuality: 'high',
  },
  {
    id: '1080p60',
    label: '1080p60 (Full HD)',
    shortLabel: '1080p60',
    width: 1920,
    height: 1080,
    frameRate: 60,
    maxBitrate: 4_000_000,
    subscriberQuality: 'high',
  },
  {
    id: '720p30',
    label: '720p30 (HD)',
    shortLabel: '720p',
    width: 1280,
    height: 720,
    frameRate: 30,
    maxBitrate: 1_700_000,
    subscriberQuality: 'medium',
  },
  {
    id: '360p',
    label: '360p (Standard)',
    shortLabel: '360p',
    width: 640,
    height: 360,
    frameRate: 24,
    maxBitrate: 450_000,
    subscriberQuality: 'low',
  },
  {
    id: '180p',
    label: '180p (Data Saver)',
    shortLabel: '180p',
    width: 320,
    height: 180,
    frameRate: 15,
    maxBitrate: 160_000,
    subscriberQuality: 'low',
  },
];

export function getVideoQualitySpec(preset: VideoQualityPreset): VideoQualitySpec {
  return (
    VIDEO_QUALITY_PRESETS.find((item) => item.id === preset) ?? VIDEO_QUALITY_PRESETS[0]
  );
}

export function readSavedVideoQuality(): VideoQualityPreset {
  try {
    const saved = localStorage.getItem(VIDEO_QUALITY_STORAGE_KEY);
    if (saved && VIDEO_QUALITY_PRESETS.some((item) => item.id === saved)) {
      return saved as VideoQualityPreset;
    }
  } catch {
    // Ignore storage access errors in restricted webviews.
  }
  return 'auto';
}

export function saveVideoQuality(preset: VideoQualityPreset): void {
  try {
    localStorage.setItem(VIDEO_QUALITY_STORAGE_KEY, preset);
  } catch {
    // Ignore storage access errors.
  }
}

export interface VideoCallImpl {
  connectionStatus$: Observable<ConnectionStatus>;
  participants$: Observable<Map<string, ParticipantInfo>>;
  localVideoTrack$: Observable<AttachableTrack | null>;
  localAudioTrack$: Observable<AttachableTrack | null>;
  localScreenShareTrack$: Observable<AttachableTrack | null>;
  isCameraEnabled$: Observable<boolean>;
  isMicrophoneEnabled$: Observable<boolean>;
  isScreenShareEnabled$: Observable<boolean>;
  error$: Observable<string>;
  /**
   * Emits when the media server forcibly removed us from the call (e.g. the
   * practitioner closed the consultation). Distinct from a normal disconnect:
   * the UI should tear the call down and navigate away rather than wait for a
   * reconnect.
   */
  removedByServer$: Observable<void>;
  audioPlaybackBlocked$?: Observable<boolean>;
  videoQuality$?: Observable<VideoQualityState>;

  connect(config: VideoCallConfig, deviceIds?: VideoCallDeviceIds): Promise<void>;
  disconnect(): Promise<void>;
  startAudio?(): Promise<void>;
  enableCamera(enable: boolean): Promise<void>;
  enableMicrophone(enable: boolean): Promise<void>;
  toggleCamera(): Promise<void>;
  toggleMicrophone(): Promise<void>;
  startScreenShare(): Promise<void>;
  stopScreenShare(): Promise<void>;
  toggleScreenShare(): Promise<void>;
  switchCamera(deviceId: string): Promise<void>;
  switchMicrophone(deviceId: string): Promise<void>;
  switchSpeaker(deviceId: string): Promise<void>;
  setVideoQuality?(preset: VideoQualityPreset): Promise<void>;
  supportsBackgroundBlur(): Promise<boolean>;
  setBackgroundBlur(enabled: boolean): Promise<void>;
  isConnected(): boolean;
}
