import fs from 'fs';
import os from 'os';
import path from 'path';
import axios from 'axios';
import { nanoid } from 'nanoid';
import { Transform } from 'stream';
import { pipeline } from 'stream/promises';
import type { Readable } from 'stream';
import type * as t from '../types';
import { internalServiceHeaders } from '../internal-service-auth';
import logger from '../logger';

const MAX_ATTEMPTS = 3;

async function spool(file: Readable, signal: AbortSignal): Promise<{ filePath: string; size: number }> {
  const filePath = path.join(os.tmpdir(), `codeapi-upload-${nanoid()}`);
  let size = 0;
  const counter = new Transform({
    transform(chunk: Buffer, _encoding, callback) {
      size += chunk.length;
      callback(null, chunk);
    },
  });
  try {
    await pipeline(file, counter, fs.createWriteStream(filePath), { signal });
  } catch (error) {
    await fs.promises.rm(filePath, { force: true });
    throw error;
  }
  return { filePath, size };
}

/**
 * Streams a busboy file to the file server with a known Content-Length and
 * checks the stored size, retrying when the object comes back short.
 */
export async function putToFileServer(
  file: Readable,
  url: string,
  headers: Record<string, string>,
  maxSize: number,
  signal: AbortSignal,
): Promise<t.UploadResult> {
  const { filePath, size } = await spool(file, signal);
  try {
    for (let attempt = 1; attempt <= MAX_ATTEMPTS; attempt++) {
      const response = await axios.put<t.UploadResult>(url, fs.createReadStream(filePath), {
        headers: internalServiceHeaders({ ...headers, 'Content-Length': String(size) }),
        maxBodyLength: maxSize,
        maxContentLength: maxSize,
        signal,
      });
      const stored = response.data.size;
      if (stored == null || stored === size) {
        return response.data;
      }
      logger.warn(`Upload size mismatch for ${url}: sent ${size}, stored ${stored} (attempt ${attempt}/${MAX_ATTEMPTS})`);
    }
    throw new Error('Upload size mismatch');
  } finally {
    await fs.promises.rm(filePath, { force: true });
  }
}
