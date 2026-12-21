package main

import (
	"bufio"
	"bytes"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"os"
)

// Document is one searchable unit. Text is what gets embedded; Team is metadata you can filter on.
type Document struct {
	ID    string `json:"id"`
	Team  string `json:"team"`
	Title string `json:"title"`
	Text  string `json:"text"`
}

// sampleCorpus is compiled into the binary so `semsearch ingest` works from any directory.
//
//go:embed runbooks.jsonl
var sampleCorpus []byte

// LoadDocuments reads a JSONL file (one Document per line). An empty path loads the built-in sample.
func LoadDocuments(path string) ([]Document, error) {
	if path == "" {
		return parseJSONL(bytes.NewReader(sampleCorpus), "built-in runbooks.jsonl")
	}
	f, err := os.Open(path)
	if err != nil {
		return nil, err
	}
	defer f.Close()
	return parseJSONL(f, path)
}

func parseJSONL(r io.Reader, name string) ([]Document, error) {
	var docs []Document
	sc := bufio.NewScanner(r)
	sc.Buffer(make([]byte, 0, 64*1024), 4*1024*1024) // allow lines up to 4 MB
	for line := 1; sc.Scan(); line++ {
		raw := bytes.TrimSpace(sc.Bytes())
		if len(raw) == 0 {
			continue
		}
		var d Document
		if err := json.Unmarshal(raw, &d); err != nil {
			return nil, fmt.Errorf("%s line %d: %w", name, line, err)
		}
		if d.ID == "" || d.Text == "" {
			return nil, fmt.Errorf("%s line %d: \"id\" and \"text\" are required", name, line)
		}
		docs = append(docs, d)
	}
	if err := sc.Err(); err != nil {
		return nil, fmt.Errorf("reading %s: %w", name, err)
	}
	return docs, nil
}
