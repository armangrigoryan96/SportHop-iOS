// Checks an uploaded profile photo and strips its metadata without decoding pixels (cheap enough
// for an Edge Function). The app sends a JPEG it already resized and re-encoded; anything else is
// rejected. Kept: the image data and APP2 ICC colour profile. Dropped: EXIF (incl. GPS and
// orientation), XMP, IPTC, comments and every other APPn segment.

export const MAX_PHOTO_BYTES = 10 * 1024 * 1024;
export const MAX_PHOTO_EDGE = 1600;

export type JpegResult =
  | { ok: true; bytes: Uint8Array; width: number; height: number }
  | { ok: false; reason: "too_large" | "not_jpeg" | "malformed" | "too_many_pixels" };

const SOI = 0xd8, EOI = 0xd9, SOS = 0xda;

export function cleanJpeg(input: Uint8Array): JpegResult {
  if (input.length > MAX_PHOTO_BYTES) return { ok: false, reason: "too_large" };
  if (input.length < 4 || input[0] !== 0xff || input[1] !== SOI) return { ok: false, reason: "not_jpeg" };

  const parts: Uint8Array[] = [input.subarray(0, 2)];
  let width = 0, height = 0;
  let i = 2;
  while (i < input.length) {
    if (input[i] !== 0xff) return { ok: false, reason: "malformed" };
    const marker = input[i + 1];
    if (marker === undefined) return { ok: false, reason: "malformed" };
    if (marker === 0xff) { i += 1; continue; } // fill byte
    if (marker === EOI) return { ok: false, reason: "malformed" }; // no image data
    if (marker === SOI || (marker >= 0xd0 && marker <= 0xd7)) return { ok: false, reason: "malformed" };
    if (i + 4 > input.length) return { ok: false, reason: "malformed" };
    const length = (input[i + 2] << 8) | input[i + 3];
    const end = i + 2 + length;
    if (length < 2 || end > input.length) return { ok: false, reason: "malformed" };

    // Start of frame (baseline, extended, progressive): height and width.
    if ((marker >= 0xc0 && marker <= 0xc3) || (marker >= 0xc5 && marker <= 0xc7) ||
        (marker >= 0xc9 && marker <= 0xcb) || (marker >= 0xcd && marker <= 0xcf)) {
      if (length < 7) return { ok: false, reason: "malformed" };
      height = (input[i + 5] << 8) | input[i + 6];
      width = (input[i + 7] << 8) | input[i + 8];
    }

    const isApp = marker >= 0xe0 && marker <= 0xef;
    const keep = marker === 0xfe ? false
      : !isApp ? true
      : marker === 0xe2 && startsWith(input, i + 4, "ICC_PROFILE\0");
    if (keep) parts.push(input.subarray(i, end));

    if (marker === SOS) {
      // Entropy-coded data runs to the end; it must finish with EOI.
      if (input[input.length - 2] !== 0xff || input[input.length - 1] !== EOI) return { ok: false, reason: "malformed" };
      parts.push(input.subarray(end));
      if (!width || !height) return { ok: false, reason: "malformed" };
      if (Math.max(width, height) > MAX_PHOTO_EDGE) return { ok: false, reason: "too_many_pixels" };
      return { ok: true, bytes: concat(parts), width, height };
    }
    i = end;
  }
  return { ok: false, reason: "malformed" };
}

function startsWith(bytes: Uint8Array, at: number, text: string): boolean {
  for (let k = 0; k < text.length; k++) if (bytes[at + k] !== text.charCodeAt(k)) return false;
  return true;
}

function concat(parts: Uint8Array[]): Uint8Array {
  const out = new Uint8Array(parts.reduce((n, p) => n + p.length, 0));
  let at = 0;
  for (const p of parts) { out.set(p, at); at += p.length; }
  return out;
}
