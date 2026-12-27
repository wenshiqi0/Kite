import { check } from "@kite/protocol";
import { bounded, sha256 } from "@kite/runtime";
import { filename, readGeneratedImage, uploadedFile } from "./uploads";

const EDGE = 512;
const MAX_THUMBNAIL = 96 * 1024;
const MAX_PIXELS = 32 * 1024 * 1024;

async function videoFrame(data: Buffer): Promise<Buffer> {
  // Give the decoder only the checked bytes. cache:pipe allows a seek to an
  // MP4 index at EOF without allowing the demuxer to open files or URLs.
  const child = Bun.spawn(
    [
      "ffmpeg",
      "-nostdin",
      "-loglevel",
      "error",
      "-protocol_whitelist",
      "cache,pipe",
      "-format_whitelist",
      "mov,mp4,m4a,3gp,3g2,mj2,matroska,webm,avi,mpeg,ogg",
      "-read_ahead_limit",
      "-1",
      "-max_pixels",
      String(MAX_PIXELS),
      "-threads",
      "1",
      "-i",
      "cache:pipe:0",
      "-map",
      "0:v:0",
      "-frames:v",
      "1",
      "-vf",
      `scale='min(${EDGE},iw)':'min(${EDGE},ih)':force_original_aspect_ratio=decrease`,
      "-threads",
      "1",
      "-f",
      "image2pipe",
      "-c:v",
      "png",
      "pipe:1",
    ],
    { stdin: data, stdout: "pipe", stderr: "ignore", timeout: 6000, killSignal: "SIGKILL" },
  );
  const [status, frame] = await Promise.all([child.exited, bounded(child.stdout, 2 * 1024 * 1024)]);
  check(status === 0 && frame.length > 0, "video poster unavailable");
  return frame;
}

async function thumbnail(data: Buffer): Promise<Buffer> {
  let image = new Bun.Image(data, { maxPixels: MAX_PIXELS });
  try {
    await image.metadata();
  } catch (error) {
    if ((error as NodeJS.ErrnoException).code !== "ERR_IMAGE_UNKNOWN_FORMAT") throw error;
    image = new Bun.Image(await videoFrame(data), { maxPixels: EDGE * EDGE });
  }
  for (const [edge, quality] of [
    [EDGE, 72],
    [320, 60],
  ] as const) {
    const bytes = await image
      .resize(edge, edge, { fit: "inside", withoutEnlargement: true })
      .webp({ quality })
      .buffer();
    if (bytes.length > 0 && bytes.length <= MAX_THUMBNAIL) return bytes;
  }
  throw new Error("thumbnail exceeds byte limit");
}

/** A list request must never fetch an external URL or return the original on failure. */
export async function attachmentThumbnail(id: string, name: string): Promise<Buffer> {
  filename(name);
  const source = id.length === 64 ? readGeneratedImage(id) : uploadedFile(id, name);
  const data = await thumbnail(source);
  const header = { id, name, sourceSize: source.length, size: data.length, sha256: sha256(data) };
  return Buffer.concat([Buffer.from(`${JSON.stringify(header)}\n`), data]);
}
