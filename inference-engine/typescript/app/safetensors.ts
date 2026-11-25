import { closeSync, fstatSync, openSync, readSync } from "node:fs";

export interface Tensor {
  dtype: string;
  shape: number[];
  values: Float32Array | Int32Array;
}

interface HeaderEntry {
  dtype: string;
  shape: number[];
  data_offsets: [number, number];
}

function readExactly(fd: number, into: Uint8Array, position: number): void {
  let done = 0;
  while (done < into.length) {
    const n = readSync(fd, into, done, into.length - done, position + done);
    if (n === 0) throw new Error("unexpected end of file");
    done += n;
  }
}

/**
 * The data section is read straight into one fresh ArrayBuffer, so it starts
 * 4-byte aligned whatever the header length (GPT-2's isn't a multiple of 4)
 * and every tensor is a zero-copy typed-array view into it. GPT-2's 548 MB of
 * weights therefore take about 548 MB of memory.
 */
export function loadTensors(path: string): Map<string, Tensor> {
  const fd = openSync(path, "r");
  try {
    const lenBytes = new Uint8Array(8);
    readExactly(fd, lenBytes, 0);
    const headerLen = Number(new DataView(lenBytes.buffer).getBigUint64(0, true));
    const headerBytes = new Uint8Array(headerLen);
    readExactly(fd, headerBytes, 8);
    const header = JSON.parse(new TextDecoder().decode(headerBytes)) as Record<string, HeaderEntry>;

    const dataStart = 8 + headerLen;
    const data = new ArrayBuffer(fstatSync(fd).size - dataStart);
    readExactly(fd, new Uint8Array(data), dataStart);

    const tensors = new Map<string, Tensor>();
    for (const [name, info] of Object.entries(header)) {
      if (name === "__metadata__") continue;
      const [start, end] = info.data_offsets;
      const count = (end - start) / 4;
      // Offsets are normally multiples of 4; copy the odd one that isn't.
      const buffer = start % 4 === 0 ? data : data.slice(start, end);
      const at = start % 4 === 0 ? start : 0;
      let values: Float32Array | Int32Array;
      if (info.dtype === "F32") values = new Float32Array(buffer, at, count);
      else if (info.dtype === "I32") values = new Int32Array(buffer, at, count);
      else throw new Error(`unsupported dtype ${info.dtype}`);
      tensors.set(name, { dtype: info.dtype, shape: info.shape, values });
    }
    return tensors;
  } finally {
    closeSync(fd);
  }
}
