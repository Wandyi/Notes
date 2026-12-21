// Command semsearch is a minimal semantic search engine. It turns documents into vectors with an
// embedding model, stores the vectors in Qdrant, and answers natural-language questions by finding
// the stored vectors closest to the question's vector.
//
//	semsearch ingest [-file docs.jsonl] [-recreate]
//	semsearch search [-k 5] [-team dns] "your question"
//
// Connection settings come from environment variables (defaults in parentheses):
//
//	QDRANT_HOST    (localhost)
//	QDRANT_PORT    (6334, the gRPC port)
//	COLLECTION     (runbooks)
//	EMBED_URL      (http://localhost:11434/v1, Ollama's OpenAI-compatible API)
//	EMBED_MODEL    (nomic-embed-text)
//	EMBED_API_KEY  (unset; only needed for hosted providers)
//	DOC_PREFIX     ("search_document: ")
//	QUERY_PREFIX   ("search_query: ")
//
// The two prefixes are specific to nomic-embed-text, which was trained to expect them. Set both to
// the empty string when you use a model that was not.
package main

import (
	"context"
	"errors"
	"flag"
	"fmt"
	"os"
	"os/signal"
	"strconv"
	"strings"
	"time"
)

type config struct {
	qdrantHost  string
	qdrantPort  int
	collection  string
	embedURL    string
	embedModel  string
	embedAPIKey string
	docPrefix   string
	queryPrefix string
}

// env returns the variable's value, or def if it is unset. A variable set to the empty string
// counts as set, which is how you switch the nomic-specific prefixes off.
func env(key, def string) string {
	if v, ok := os.LookupEnv(key); ok {
		return v
	}
	return def
}

func loadConfig() (config, error) {
	port, err := strconv.Atoi(env("QDRANT_PORT", "6334"))
	if err != nil {
		return config{}, fmt.Errorf("QDRANT_PORT: %w", err)
	}
	return config{
		qdrantHost:  env("QDRANT_HOST", "localhost"),
		qdrantPort:  port,
		collection:  env("COLLECTION", "runbooks"),
		embedURL:    env("EMBED_URL", "http://localhost:11434/v1"),
		embedModel:  env("EMBED_MODEL", "nomic-embed-text"),
		embedAPIKey: env("EMBED_API_KEY", ""),
		docPrefix:   env("DOC_PREFIX", "search_document: "),
		queryPrefix: env("QUERY_PREFIX", "search_query: "),
	}, nil
}

var errUsage = errors.New("usage")

func usage() {
	fmt.Fprint(os.Stderr, `usage:
  semsearch ingest [-file docs.jsonl] [-recreate] [-batch 32]
  semsearch search [-k 5] [-team NAME] "your question"

Flags must come before the question. Run "semsearch <command> -h" for flag details.
`)
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt)
	err := run(ctx, os.Args[1:])
	stop()
	switch {
	case errors.Is(err, errUsage):
		os.Exit(2)
	case err != nil:
		fmt.Fprintln(os.Stderr, "error:", err)
		os.Exit(1)
	}
}

func run(ctx context.Context, args []string) error {
	if len(args) == 0 {
		usage()
		return errUsage
	}
	cfg, err := loadConfig()
	if err != nil {
		return err
	}
	switch args[0] {
	case "ingest":
		return runIngest(ctx, cfg, args[1:])
	case "search":
		return runSearch(ctx, cfg, args[1:])
	case "help", "-h", "--help":
		usage()
		return nil
	}
	fmt.Fprintf(os.Stderr, "unknown command %q\n\n", args[0])
	usage()
	return errUsage
}

func runIngest(ctx context.Context, cfg config, args []string) error {
	fs := flag.NewFlagSet("ingest", flag.ExitOnError)
	file := fs.String("file", "", "JSONL file of documents to ingest (default: the built-in sample runbooks)")
	recreate := fs.Bool("recreate", false, "delete and rebuild the collection first (required after changing EMBED_MODEL)")
	batch := fs.Int("batch", 32, "documents sent to the embedding model per request")
	fs.Parse(args)
	if *batch < 1 {
		return errors.New("-batch must be at least 1")
	}

	docs, err := LoadDocuments(*file)
	if err != nil {
		return err
	}
	if len(docs) == 0 {
		return errors.New("no documents to ingest")
	}

	embedder := NewEmbedder(cfg.embedURL, cfg.embedModel, cfg.embedAPIKey)
	store, err := NewStore(cfg.qdrantHost, cfg.qdrantPort, cfg.collection)
	if err != nil {
		return err
	}
	defer store.Close()

	start := time.Now()
	for i := 0; i < len(docs); i += *batch {
		chunk := docs[i:min(i+*batch, len(docs))]
		texts := make([]string, len(chunk))
		for j, d := range chunk {
			texts[j] = cfg.docPrefix + d.Title + "\n\n" + d.Text
		}
		vectors, err := embedder.Embed(ctx, texts)
		if err != nil {
			return err
		}

		// The first batch reveals the model's vector size, which the collection must be created with.
		if i == 0 {
			dim := len(vectors[0])
			created, err := store.EnsureCollection(ctx, uint64(dim), *recreate)
			if err != nil {
				return err
			}
			if created {
				fmt.Printf("created collection %q: %d-dimensional vectors, cosine distance\n", cfg.collection, dim)
			}
		}

		if err := store.Upsert(ctx, chunk, vectors); err != nil {
			return fmt.Errorf("writing to qdrant: %w", err)
		}
		fmt.Printf("embedded and stored %d/%d documents\n", i+len(chunk), len(docs))
	}

	total, err := store.Count(ctx)
	if err != nil {
		return err
	}
	fmt.Printf("done in %s; collection %q now holds %d points\n",
		time.Since(start).Round(time.Millisecond), cfg.collection, total)
	return nil
}

func runSearch(ctx context.Context, cfg config, args []string) error {
	fs := flag.NewFlagSet("search", flag.ExitOnError)
	k := fs.Uint64("k", 5, "number of results to return")
	team := fs.String("team", "", "only search documents whose team is exactly this (dns, dhcp, kubernetes, kafka, postgres, network, identity)")
	fs.Parse(args)
	query := strings.Join(fs.Args(), " ")
	if query == "" {
		return errors.New(`search needs a question, e.g.  semsearch search "why do my pods keep restarting"`)
	}

	embedder := NewEmbedder(cfg.embedURL, cfg.embedModel, cfg.embedAPIKey)
	store, err := NewStore(cfg.qdrantHost, cfg.qdrantPort, cfg.collection)
	if err != nil {
		return err
	}
	defer store.Close()

	vectors, err := embedder.Embed(ctx, []string{cfg.queryPrefix + query})
	if err != nil {
		return err
	}
	hits, err := store.Search(ctx, vectors[0], *k, *team)
	if err != nil {
		return err
	}
	if len(hits) == 0 {
		fmt.Println("no results")
		return nil
	}
	for i, h := range hits {
		fmt.Printf("%d. %.3f  [%s] %s\n   %s\n\n", i+1, h.Score, h.Doc.Team, h.Doc.Title, truncate(h.Doc.Text, 150))
	}
	return nil
}

// truncate shortens s to at most n runes, adding "..." when it cuts.
func truncate(s string, n int) string {
	r := []rune(s)
	if len(r) <= n {
		return s
	}
	return string(r[:n]) + "..."
}
