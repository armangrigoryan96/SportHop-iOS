/** Longest edge of an avatar thumbnail: sharp in a 40 pt circle at 3x, ~10 KB. */
export const THUMBNAIL_EDGE = 200;

export type RawImage = { width: number; height: number; data: Uint8Array };
export type JpegCodec = {
  decode(jpeg: Uint8Array): RawImage;
  encode(image: RawImage, quality: number): Uint8Array;
};

/** Box-averages a cleaned photo (≤ 1600 px, RGBA after decoding) down to THUMBNAIL_EDGE. */
export function makeThumbnail(jpeg: Uint8Array, codec: JpegCodec): Uint8Array | null {
  let source: RawImage;
  try {
    source = codec.decode(jpeg);
  } catch {
    return null;
  }
  const scale = Math.min(1, THUMBNAIL_EDGE / Math.max(source.width, source.height));
  const width = Math.max(1, Math.round(source.width * scale));
  const height = Math.max(1, Math.round(source.height * scale));
  const out = new Uint8Array(width * height * 4);
  for (let y = 0; y < height; y++) {
    const y0 = Math.floor((y * source.height) / height);
    const y1 = Math.max(y0 + 1, Math.floor(((y + 1) * source.height) / height));
    for (let x = 0; x < width; x++) {
      const x0 = Math.floor((x * source.width) / width);
      const x1 = Math.max(x0 + 1, Math.floor(((x + 1) * source.width) / width));
      let r = 0, g = 0, b = 0;
      for (let sy = y0; sy < y1; sy++) {
        for (let sx = x0; sx < x1; sx++) {
          const i = (sy * source.width + sx) * 4;
          r += source.data[i];
          g += source.data[i + 1];
          b += source.data[i + 2];
        }
      }
      const n = (y1 - y0) * (x1 - x0);
      const o = (y * width + x) * 4;
      out[o] = r / n;
      out[o + 1] = g / n;
      out[o + 2] = b / n;
      out[o + 3] = 255;
    }
  }
  return codec.encode({ width, height, data: out }, 80);
}
