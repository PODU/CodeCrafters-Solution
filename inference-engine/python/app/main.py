import json
import sys

from app.model import Model
from app.safetensors import load_tensors
from app.sampling import argmax, sample_token


def read_json(path):
    with open(path) as f:
        return json.load(f)


def emit(value):
    print(json.dumps(value))


def inspect(path):
    tensors = load_tensors(path)
    summaries = []
    for name in sorted(tensors):
        tensor = tensors[name]
        summaries.append(
            {
                "name": name,
                "dtype": tensor["dtype"],
                "shape": tensor["shape"],
                "first": tensor["values"][:4].tolist(),
            }
        )
    emit(summaries)


def read_random(count):
    numbers = [float(item) for item in sys.stdin.read().split()]
    if len(numbers) < count:
        raise SystemExit(f"expected {count} random numbers on stdin, got {len(numbers)}")
    return numbers


def main():
    # You can use print statements as follows for debugging, they'll be visible when running tests.
    print("Logs from your program will appear here!", file=sys.stderr)

    if len(sys.argv) < 3:
        print("usage: your_program.sh <command> [<args>...]", file=sys.stderr)
        raise SystemExit(1)
    command, args = sys.argv[1], sys.argv[2:]

    if command == "inspect":
        inspect(args[0])
    elif command == "embed":
        model = Model(load_tensors(args[0]))
        emit(model.embed(read_json(args[1])))
    elif command in ("attn", "block"):
        model = Model(load_tensors(args[0]), read_json(args[1]))
        layer = int(args[2])
        rows = read_json(args[3])
        cache = {"keys": [], "values": []}
        if command == "attn":
            emit(model.attention(layer, rows, cache))
        else:
            emit(model.block(layer, rows, cache))
    elif command == "logits":
        model = Model(load_tensors(args[0]), read_json(args[1]))
        emit(model.logits(read_json(args[2])))
    elif command == "generate":
        model = Model(load_tensors(args[0]), read_json(args[1]))
        ids = read_json(args[2])
        spec = read_json(args[3])
        count = spec["count"]

        def pick(step, logits):
            return argmax(logits)

        if "temperature" in spec:
            random = read_random(count)
            temperature = spec["temperature"]
            top_p = spec.get("top_p", 1)

            def pick(step, logits):
                if temperature <= 0:
                    return argmax(logits)
                return sample_token(logits, temperature, top_p, random[step])

        emit(model.generate(ids, count, pick))
    else:
        print(f"Unknown command {command}", file=sys.stderr)
        raise SystemExit(1)


if __name__ == "__main__":
    main()
