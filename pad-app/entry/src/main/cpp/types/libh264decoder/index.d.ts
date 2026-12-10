export const attachSurface: (surfaceId: string) => boolean;
export const detachSurface: () => void;
export const decodeFrame: (data: ArrayBuffer, isKeyFrame: boolean, width: number, height: number) => boolean;
export const release: () => void;
