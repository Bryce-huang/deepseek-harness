/** Controlled browser audio devices with real Recording ownership and conversion. */
import { vi, type Mock } from 'vitest'
import { Recording } from '../src/client/audio.ts'

/** The stream literal's shape, named so the fixture's ports stay portable. */
type AudioStream = { getTracks: () => AudioTrack[]; getAudioTracks: () => AudioTrack[] }
/** The audio track literal's shape (an EventTarget assigned a stop spy). */
type AudioTrack = EventTarget & Partial<{ stop: Mock<() => unknown>; label: string; getSettings: () => MediaTrackSettings }>

/** The audio devices, recordings, and resource observations one test controls. */
export interface AudioFixture {
  readonly recording: Recording
  readonly getUserMedia: Mock<(constraints: MediaStreamConstraints) => Promise<AudioStream>>
  readonly stream: AudioStream
  readonly track: AudioTrack
  readonly trackStop: Mock<() => unknown>
  readonly close: Mock<() => Promise<void>>
  readonly disposed: Mock<() => unknown>
  readonly decoding: Mock<(data: ArrayBuffer) => Promise<{ duration: number }>>
  readonly rendering: Mock<() => Promise<{ getChannelData: () => Float32Array }>>
  readonly offline: Mock<(channels: number, frames: number, rate: number) => { startRendering: unknown }>
  readonly failRecorder: () => void
}

/**
 * Build the fixture's audio devices; the returns are named in {@link AudioFixture} for portability.
 * @param options - device failures or an empty final recording.
 * @returns the recording, device controls, and resource observations.
 */
function build(options: { empty?: boolean; recorderError?: boolean; constructError?: boolean } = {}): AudioFixture {
  const trackStop = vi.fn(), close = vi.fn(async () => {}), disposed = vi.fn()
  const decoding = vi.fn(async (_data: ArrayBuffer) => ({ duration: 2 }))
  const rendering = vi.fn(async () => ({ getChannelData: () => new Float32Array([0.5, -0.5]) }))
  let failRecorder: () => void
  class Recorder {
    state = 'inactive'
    mimeType = 'audio/webm'
    ondataavailable?: (event: { data: Blob }) => void
    onstop?: () => void
    onerror?: () => void
    constructor() {
      if (options.constructError) throw new Error('recorder unavailable')
      failRecorder = () => { this.onerror!() }
    }
    start() { this.state = 'recording' }
    stop() {
      this.state = 'inactive'
      queueMicrotask(() => {
        this.ondataavailable?.({ data: new Blob() })
        if (!options.empty) this.ondataavailable?.({ data: new Blob(['final audio']) })
        if (options.recorderError) this.onerror?.()
        else this.onstop?.()
      })
    }
  }
  const offline = vi.fn(function Offline(_channels: number, _frames: number, _rate: number) {
    return { destination: {}, createBufferSource: () => ({ buffer: null, connect() {}, start() {} }), startRendering: rendering }
  })
  const track = new EventTarget()
  const audioTrack = Object.assign(track, { stop: trackStop, label: 'Fixture microphone',
    getSettings: (): MediaTrackSettings => ({ groupId: 'fixture-input' }) })
  const stream = { getTracks: () => [audioTrack], getAudioTracks: () => [audioTrack] }
  const getUserMedia = vi.fn(async (_constraints: MediaStreamConstraints) => stream)
  vi.stubGlobal('navigator', { mediaDevices: { getUserMedia } })
  vi.stubGlobal('MediaRecorder', Recorder)
  vi.stubGlobal('AudioContext', function Audio() { return { state: 'running', close, decodeAudioData: decoding,
    createMediaStreamSource: () => ({ connect: vi.fn() }),
    createAnalyser: () => ({ fftSize: 256, getFloatTimeDomainData: (buffer: Float32Array) => { buffer.fill(0.25) } }),
  } })
  vi.stubGlobal('OfflineAudioContext', offline)
  return { recording: new Recording(disposed), getUserMedia, stream, track, trackStop, close, disposed, decoding, rendering, offline,
    failRecorder: () => { failRecorder() } }
}

/**
 * Install per-test audio devices; callers restore globals and release acquired recordings.
 * @param options - device failures or an empty final recording.
 * @returns the recording, device controls, and resource observations.
 */
export function captureFixture(options: { empty?: boolean; recorderError?: boolean; constructError?: boolean } = {}): AudioFixture {
  return build(options)
}
