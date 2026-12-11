import { Injectable } from '@angular/core';
import { getVideoQualitySpec, readSavedVideoQuality } from './video-call.types';

export type MediaPermissionState = 'prompt' | 'granted' | 'denied' | 'unsupported';

export interface MediaPermissionStatus {
  microphone: MediaPermissionState;
  camera: MediaPermissionState;
}

export interface MediaPermissionRequestResult {
  audioGranted: boolean;
  videoGranted: boolean;
  audioError?: unknown;
  videoError?: unknown;
}

@Injectable({
  providedIn: 'root',
})
export class MediaPermissionService {
  async queryStates(): Promise<MediaPermissionStatus> {
    if (!navigator.mediaDevices?.getUserMedia) {
      return { microphone: 'unsupported', camera: 'unsupported' };
    }
    const [microphone, camera] = await Promise.all([
      this.querySingle('microphone'),
      this.querySingle('camera'),
    ]);
    return { microphone, camera };
  }

  private async querySingle(name: 'microphone' | 'camera'): Promise<MediaPermissionState> {
    try {
      if (!navigator.permissions?.query) {
        return 'prompt';
      }
      const status = await navigator.permissions.query({
        name: name as PermissionName,
      });
      if (status.state === 'granted' || status.state === 'denied') {
        return status.state;
      }
      return 'prompt';
    } catch {
      return 'prompt';
    }
  }

  /**
   * Requests microphone and/or camera access in a single combined getUserMedia call
   * first (falling back individually so a missing or blocked camera doesn't block
   * the microphone), then releases the temporary probe stream immediately.
   */
  async requestMediaAccess(options: {
    audio: boolean;
    video: boolean;
    cameraDeviceId?: string | null;
    microphoneDeviceId?: string | null;
  }): Promise<MediaPermissionRequestResult> {
    if (!navigator.mediaDevices?.getUserMedia) {
      const err = new Error('Media devices API is unavailable in this browser');
      return {
        audioGranted: false,
        videoGranted: false,
        audioError: options.audio ? err : undefined,
        videoError: options.video ? err : undefined,
      };
    }

    const result: MediaPermissionRequestResult = {
      audioGranted: !options.audio,
      videoGranted: !options.video,
    };

    const audioConstraint = this.buildAudioConstraint(options.microphoneDeviceId);
    const videoConstraint = this.buildVideoConstraint(options.cameraDeviceId);

    if (options.audio && options.video) {
      try {
        const combined = await navigator.mediaDevices.getUserMedia({
          audio: audioConstraint,
          video: videoConstraint,
        });
        this.stopStream(combined);
        result.audioGranted = true;
        result.videoGranted = true;
        return result;
      } catch {
        // Fall through to individual checks so mic can succeed even if camera fails.
      }
    }

    if (options.audio) {
      try {
        const audioStream = await navigator.mediaDevices.getUserMedia({ audio: audioConstraint });
        this.stopStream(audioStream);
        result.audioGranted = true;
      } catch (audioErr) {
        if (options.microphoneDeviceId && this.isConstraintError(audioErr)) {
          try {
            const fallbackAudio = await navigator.mediaDevices.getUserMedia({ audio: true });
            this.stopStream(fallbackAudio);
            result.audioGranted = true;
          } catch (fallbackErr) {
            result.audioGranted = false;
            result.audioError = fallbackErr;
          }
        } else {
          result.audioGranted = false;
          result.audioError = audioErr;
        }
      }
    }

    if (options.video) {
      try {
        const videoStream = await navigator.mediaDevices.getUserMedia({ video: videoConstraint });
        this.stopStream(videoStream);
        result.videoGranted = true;
      } catch (videoErr) {
        if (options.cameraDeviceId && this.isConstraintError(videoErr)) {
          try {
            const fallbackVideo = await navigator.mediaDevices.getUserMedia({ video: true });
            this.stopStream(fallbackVideo);
            result.videoGranted = true;
          } catch (fallbackErr) {
            result.videoGranted = false;
            result.videoError = fallbackErr;
          }
        } else {
          result.videoGranted = false;
          result.videoError = videoErr;
        }
      }
    }

    return result;
  }

  isPermissionDeniedError(err: unknown): boolean {
    if (err instanceof DOMException) {
      return err.name === 'NotAllowedError' || err.name === 'PermissionDeniedError' || err.name === 'SecurityError';
    }
    const message = err instanceof Error ? err.message.toLowerCase() : String(err || '').toLowerCase();
    return message.includes('permission') || message.includes('notallowed');
  }

  private isConstraintError(err: unknown): boolean {
    return (
      err instanceof DOMException &&
      (err.name === 'OverconstrainedError' || err.name === 'NotFoundError')
    );
  }

  private buildAudioConstraint(deviceId?: string | null): boolean | MediaTrackConstraints {
    if (deviceId && deviceId !== 'default' && deviceId !== 'communications') {
      return { deviceId: { ideal: deviceId } };
    }
    return true;
  }

  private buildVideoConstraint(deviceId?: string | null): MediaTrackConstraints {
    const spec = getVideoQualitySpec(readSavedVideoQuality());
    const baseDevice: MediaTrackConstraints = deviceId
      ? { deviceId: { ideal: deviceId } }
      : { facingMode: { ideal: 'user' } };
    return {
      ...baseDevice,
      width: { ideal: spec.width },
      height: { ideal: spec.height },
      frameRate: { ideal: spec.frameRate },
    };
  }

  private stopStream(stream: MediaStream | null): void {
    stream?.getTracks().forEach(t => t.stop());
  }
}
