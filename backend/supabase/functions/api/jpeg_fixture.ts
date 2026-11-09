// Test fixture shared by jpeg.test.ts and router.test.ts.
function segment(marker: number, payload: number[]): number[] {
  const length = payload.length + 2;
  return [0xff, marker, length >> 8, length & 0xff, ...payload];
}
const ascii = (text: string) => [...text].map((c) => c.charCodeAt(0));

/** A minimal JPEG-shaped file: markers are real, pixel data is filler. */
export function jpeg(options: { exif?: boolean; width?: number; height?: number } = {}): Uint8Array {
  const { exif = false, width = 1200, height = 900 } = options;
  return new Uint8Array([
    0xff, 0xd8,
    ...segment(0xe0, [...ascii("JFIF\0"), 1, 1, 0, 0, 1, 0, 1, 0, 0]),
    ...(exif ? segment(0xe1, [...ascii("Exif\0\0"), ...ascii("GPS 41.7151N 44.8271E")]) : []),
    ...segment(0xe2, [...ascii("ICC_PROFILE\0"), 1, 1, 9, 9]),
    ...segment(0xfe, ascii("comment")),
    ...segment(0xdb, new Array(65).fill(1)),
    ...segment(0xc0, [8, height >> 8, height & 0xff, width >> 8, width & 0xff, 1, 1, 0x11, 0]),
    ...segment(0xda, [1, 1, 0, 0, 0x3f, 0]),
    0x12, 0x34, 0xff, 0x00, 0x56,
    0xff, 0xd9,
  ]);
}
