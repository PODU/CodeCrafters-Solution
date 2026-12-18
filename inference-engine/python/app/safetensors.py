import json
import os
import struct

FORMATS = {"F32": "f", "I32": "i"}


def load_tensors(path):
    """Reads every tensor in a safetensors file, with all of its numbers.

    Returns {name: {"dtype", "shape", "values"}} where "values" is a flat,
    zero-copy memoryview of the file's bytes. Keeping it that way lets GPT-2's
    548 MB of weights fit in memory (a list of Python floats would need ~4 GB).
    """
    with open(path, "rb") as f:
        header_len = struct.unpack("<Q", f.read(8))[0]
        header = json.loads(f.read(header_len))
        # Read into an exactly-sized buffer: f.read() can briefly hold two
        # copies of GPT-2's 548 MB while it grows its result.
        data = bytearray(os.fstat(f.fileno()).st_size - 8 - header_len)
        f.readinto(data)

    tensors = {}
    for name, info in header.items():
        if name == "__metadata__":
            continue
        dtype = info["dtype"]
        if dtype not in FORMATS:
            raise ValueError(f"unsupported dtype {dtype}")
        start, end = info["data_offsets"]
        values = memoryview(data)[start:end].cast(FORMATS[dtype])
        tensors[name] = {"dtype": dtype, "shape": info["shape"], "values": values}
    return tensors
