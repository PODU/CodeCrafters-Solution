package main

import (
	"bufio"
	"encoding/json"
	"fmt"
	"os"
	"sort"
	"strconv"
)

func fail(err error) {
	fmt.Fprintf(os.Stderr, "error: %s\n", err)
	os.Exit(1)
}

func readJSON(path string, into any) {
	raw, err := os.ReadFile(path)
	if err != nil {
		fail(err)
	}
	if err := json.Unmarshal(raw, into); err != nil {
		fail(fmt.Errorf("%s: %w", path, err))
	}
}

func printJSON(v any) {
	encoded, err := json.Marshal(v)
	if err != nil {
		fail(err)
	}
	fmt.Println(string(encoded))
}

func loadModel(weightsPath, configPath string) *model {
	tensors, err := loadTensors(weightsPath)
	if err != nil {
		fail(err)
	}
	m := &model{tensors: tensors}
	if configPath != "" {
		readJSON(configPath, &m.cfg)
	}
	return m
}

// readRandom reads one number per new token from stdin.
func readRandom(count int) []float64 {
	scanner := bufio.NewScanner(os.Stdin)
	scanner.Split(bufio.ScanWords)
	out := make([]float64, 0, count)
	for len(out) < count && scanner.Scan() {
		v, err := strconv.ParseFloat(scanner.Text(), 64)
		if err != nil {
			fail(fmt.Errorf("bad random number %q", scanner.Text()))
		}
		out = append(out, v)
	}
	if len(out) != count {
		fail(fmt.Errorf("expected %d random numbers on stdin, got %d", count, len(out)))
	}
	return out
}

func inspect(path string) {
	tensors, err := loadTensors(path)
	if err != nil {
		fail(err)
	}
	names := make([]string, 0, len(tensors))
	for name := range tensors {
		names = append(names, name)
	}
	sort.Strings(names)

	type summary struct {
		Name  string    `json:"name"`
		DType string    `json:"dtype"`
		Shape []int     `json:"shape"`
		First []float64 `json:"first"`
	}
	summaries := make([]summary, 0, len(names))
	for _, name := range names {
		t := tensors[name]
		first := make([]float64, 0, 4)
		for _, v := range t.Values[:min(4, len(t.Values))] {
			first = append(first, float64(v))
		}
		summaries = append(summaries, summary{name, t.DType, t.Shape, first})
	}
	printJSON(summaries)
}

func main() {
	fmt.Fprintf(os.Stderr, "Logs from your program will appear here!\n")

	if len(os.Args) < 3 {
		fmt.Fprintf(os.Stderr, "usage: your_program.sh <command> [<args>...]\n")
		os.Exit(1)
	}
	args := os.Args[2:]
	need := func(n int) {
		if len(args) < n {
			fail(fmt.Errorf("%s needs %d arguments", os.Args[1], n))
		}
	}

	switch command := os.Args[1]; command {
	case "inspect":
		inspect(args[0])

	case "embed":
		need(2)
		m := loadModel(args[0], "")
		var ids []int
		readJSON(args[1], &ids)
		printJSON(m.embed(ids))

	case "attn", "block":
		need(4)
		m := loadModel(args[0], args[1])
		layer, err := strconv.Atoi(args[2])
		if err != nil {
			fail(fmt.Errorf("bad layer %q", args[2]))
		}
		var rows [][]float64
		readJSON(args[3], &rows)
		cache := &layerCache{}
		if command == "attn" {
			printJSON(m.attention(layer, rows, cache))
		} else {
			printJSON(m.block(layer, rows, cache))
		}

	case "logits":
		need(3)
		m := loadModel(args[0], args[1])
		var ids []int
		readJSON(args[2], &ids)
		printJSON(m.logits(ids))

	case "generate":
		need(4)
		m := loadModel(args[0], args[1])
		var ids []int
		readJSON(args[2], &ids)
		var spec struct {
			Count       int      `json:"count"`
			Temperature *float64 `json:"temperature"`
			TopP        *float64 `json:"top_p"`
		}
		readJSON(args[3], &spec)

		pick := func(_ int, logits []float64) int { return argmax(logits) }
		if spec.Temperature != nil {
			random := readRandom(spec.Count)
			temperature, topP := *spec.Temperature, 1.0
			if spec.TopP != nil {
				topP = *spec.TopP
			}
			pick = func(step int, logits []float64) int {
				if temperature <= 0 {
					return argmax(logits)
				}
				return sampleToken(logits, temperature, topP, random[step])
			}
		}
		printJSON(m.generate(ids, spec.Count, pick))

	default:
		fmt.Fprintf(os.Stderr, "Unknown command %s\n", command)
		os.Exit(1)
	}
}
