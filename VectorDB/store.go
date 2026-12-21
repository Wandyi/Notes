package main

import (
	"context"
	"fmt"

	"github.com/google/uuid"
	"github.com/qdrant/go-client/qdrant"
)

// pointNamespace seeds deterministic point IDs. Qdrant only accepts unsigned integers or UUIDs as
// point IDs, so each document's string ID is hashed into a UUIDv5. The same document ID always maps
// to the same point, which makes re-running ingest overwrite documents instead of duplicating them.
var pointNamespace = uuid.MustParse("6f1c3a52-8f7e-4c1e-9d55-2b8f0e6a7c41")

// Store is the slice of Qdrant this program needs: create a collection, write points, search.
type Store struct {
	client     *qdrant.Client
	collection string
}

// Hit is one search result: the stored document and how similar it is to the query.
type Hit struct {
	Score float32
	Doc   Document
}

func NewStore(host string, port int, collection string) (*Store, error) {
	client, err := qdrant.NewClient(&qdrant.Config{Host: host, Port: port})
	if err != nil {
		return nil, fmt.Errorf("connecting to qdrant at %s:%d: %w", host, port, err)
	}
	return &Store{client: client, collection: collection}, nil
}

func (s *Store) Close() error { return s.client.Close() }

// EnsureCollection creates the collection for vectors of size dim if it does not exist yet, and
// reports whether it created one.
//
// If the collection already exists with a different size, its vectors came from a different
// embedding model. Vectors from two models live in unrelated coordinate systems, so comparing them
// produces meaningless scores; refusing here is better than silently mixing them.
func (s *Store) EnsureCollection(ctx context.Context, dim uint64, recreate bool) (bool, error) {
	exists, err := s.client.CollectionExists(ctx, s.collection)
	if err != nil {
		return false, fmt.Errorf("checking collection %q: %w", s.collection, err)
	}
	if exists && recreate {
		if err := s.client.DeleteCollection(ctx, s.collection); err != nil {
			return false, fmt.Errorf("deleting collection %q: %w", s.collection, err)
		}
		exists = false
	}
	if exists {
		info, err := s.client.GetCollectionInfo(ctx, s.collection)
		if err != nil {
			return false, fmt.Errorf("reading collection %q: %w", s.collection, err)
		}
		if have := info.GetConfig().GetParams().GetVectorsConfig().GetParams().GetSize(); have != dim {
			return false, fmt.Errorf("collection %q stores %d-dimensional vectors but the embedding model "+
				"produces %d-dimensional ones; if you changed EMBED_MODEL, rerun ingest with -recreate",
				s.collection, have, dim)
		}
		return false, nil
	}

	err = s.client.CreateCollection(ctx, &qdrant.CreateCollection{
		CollectionName: s.collection,
		VectorsConfig: qdrant.NewVectorsConfig(&qdrant.VectorParams{
			Size:     dim,
			Distance: qdrant.Distance_Cosine,
		}),
	})
	if err != nil {
		return false, fmt.Errorf("creating collection %q: %w", s.collection, err)
	}

	// Index the payload field that searches filter on, so a filtered search can jump straight to
	// the matching points instead of checking every point's payload.
	_, err = s.client.CreateFieldIndex(ctx, &qdrant.CreateFieldIndexCollection{
		CollectionName: s.collection,
		FieldName:      "team",
		FieldType:      qdrant.FieldType_FieldTypeKeyword.Enum(),
		Wait:           qdrant.PtrOf(true),
	})
	if err != nil {
		return true, fmt.Errorf("indexing payload field \"team\": %w", err)
	}
	return true, nil
}

// Upsert writes one point per document. vectors[i] must be the embedding of docs[i].
func (s *Store) Upsert(ctx context.Context, docs []Document, vectors [][]float32) error {
	points := make([]*qdrant.PointStruct, len(docs))
	for i, d := range docs {
		points[i] = &qdrant.PointStruct{
			Id:      qdrant.NewID(uuid.NewSHA1(pointNamespace, []byte(d.ID)).String()),
			Vectors: qdrant.NewVectors(vectors[i]...),
			Payload: qdrant.NewValueMap(map[string]any{
				"doc_id": d.ID,
				"team":   d.Team,
				"title":  d.Title,
				"text":   d.Text,
			}),
		}
	}
	_, err := s.client.Upsert(ctx, &qdrant.UpsertPoints{
		CollectionName: s.collection,
		Wait:           qdrant.PtrOf(true), // return only once the points are searchable
		Points:         points,
	})
	return err
}

// Search returns the limit points nearest to vector, best first. A non-empty team restricts the
// search to points whose "team" payload equals it exactly.
func (s *Store) Search(ctx context.Context, vector []float32, limit uint64, team string) ([]Hit, error) {
	req := &qdrant.QueryPoints{
		CollectionName: s.collection,
		Query:          qdrant.NewQuery(vector...),
		Limit:          qdrant.PtrOf(limit),
		WithPayload:    qdrant.NewWithPayload(true),
	}
	if team != "" {
		req.Filter = &qdrant.Filter{
			Must: []*qdrant.Condition{qdrant.NewMatchKeyword("team", team)},
		}
	}

	points, err := s.client.Query(ctx, req)
	if err != nil {
		return nil, fmt.Errorf("searching %q (have you run `semsearch ingest`?): %w", s.collection, err)
	}
	hits := make([]Hit, len(points))
	for i, p := range points {
		payload := p.GetPayload()
		hits[i] = Hit{
			Score: p.GetScore(),
			Doc: Document{
				ID:    payload["doc_id"].GetStringValue(),
				Team:  payload["team"].GetStringValue(),
				Title: payload["title"].GetStringValue(),
				Text:  payload["text"].GetStringValue(),
			},
		}
	}
	return hits, nil
}

// Count returns the exact number of points in the collection.
func (s *Store) Count(ctx context.Context) (uint64, error) {
	return s.client.Count(ctx, &qdrant.CountPoints{
		CollectionName: s.collection,
		Exact:          qdrant.PtrOf(true),
	})
}
