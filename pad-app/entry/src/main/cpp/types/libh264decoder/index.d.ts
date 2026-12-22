export const attachSurface: (slot: number, surfaceId: string) => boolean;
export const detachSurface: (slot: number) => void;
export const decodeFrame: (
  slot: number,
  data: ArrayBuffer,
  isKeyFrame: boolean,
  width: number,
  height: number,
  generation: number
) => boolean;
export const setFrameRenderedCallback: (cb: (slot: number, generation: number) => void) => void;
/** Decoding stopped outside a decodeFrame() call; the slot needs a fresh IDR. */
export const setKeyFrameNeededCallback: (cb: (slot: number) => void) => void;
export const release: () => void;
