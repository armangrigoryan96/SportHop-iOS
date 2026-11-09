// Run: node --test backend/supabase/functions/api/
import { test } from "node:test";
import assert from "node:assert/strict";
import { cleanJpeg, MAX_PHOTO_BYTES } from "./jpeg.ts";
import { jpeg } from "./jpeg_fixture.ts";

const has = (bytes: Uint8Array, text: string) => Buffer.from(bytes).includes(Buffer.from(text));

test("strips EXIF/GPS and comments, keeps ICC and image data", () => {
  const result = cleanJpeg(jpeg({ exif: true }));
  assert.ok(result.ok);
  assert.equal(has(result.bytes, "Exif"), false);
  assert.equal(has(result.bytes, "GPS"), false);
  assert.equal(has(result.bytes, "comment"), false);
  assert.equal(has(result.bytes, "ICC_PROFILE"), true);
  assert.equal(has(result.bytes, "JFIF"), false);
  assert.deepEqual([result.width, result.height], [1200, 900]);
  assert.deepEqual([...result.bytes.subarray(-7)], [0x12, 0x34, 0xff, 0x00, 0x56, 0xff, 0xd9]);
  assert.ok(cleanJpeg(result.bytes).ok, "cleaned file is still a valid JPEG");
});

test("rejects non-JPEG, truncated and oversized files", () => {
  assert.deepEqual(cleanJpeg(new TextEncoder().encode("<svg xmlns=...>")), { ok: false, reason: "not_jpeg" });
  assert.deepEqual(cleanJpeg(new Uint8Array([0x89, 0x50, 0x4e, 0x47])), { ok: false, reason: "not_jpeg" });
  const full = jpeg();
  assert.deepEqual(cleanJpeg(full.subarray(0, 40)), { ok: false, reason: "malformed" });
  assert.deepEqual(cleanJpeg(full.subarray(0, full.length - 2)), { ok: false, reason: "malformed" });
  assert.deepEqual(cleanJpeg(new Uint8Array(MAX_PHOTO_BYTES + 1)), { ok: false, reason: "too_large" });
  assert.deepEqual(cleanJpeg(jpeg({ width: 4032, height: 3024 })), { ok: false, reason: "too_many_pixels" });
});
