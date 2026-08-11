// A runner speaks one protocol: a JSON request on stdin, a JSON answer on
// stdout. Everything language-specific lives behind that.
package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"io"
	"os"
	"runtime/debug"
	"sync"
	"time"

	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgtype"
)

const warmup = 200

type request struct {
	Command  string     `json:"command"`
	Corpus   []corpus   `json:"corpus"`
	Workload workload   `json:"workload"`
	Conn     connection `json:"connection"`
}

type corpus struct {
	SQL    string          `json:"sql"`
	Expect json.RawMessage `json:"expect"`
}

type workload struct {
	Mode       string            `json:"mode"`
	SQL        string            `json:"sql"`
	Params     []json.RawMessage `json:"params"`
	Iterations int               `json:"iterations"`
	Workers    int               `json:"workers"`
}

type connection struct {
	Host     string `json:"host"`
	Port     int    `json:"port"`
	Database string `json:"database"`
	User     string `json:"user"`
	Password string `json:"password"`
}

func main() {
	body, err := io.ReadAll(os.Stdin)
	must(err)

	decoder := json.NewDecoder(bytes.NewReader(body))
	decoder.UseNumber()
	var req request
	must(decoder.Decode(&req))

	answer := map[string]any{"client": "pgx"}

	if req.Command == "version" {
		answer["version"] = version()
		emit(answer)
		return
	}

	ctx := context.Background()
	switch req.Command {
	case "corpus":
		conn := open(ctx, req.Conn, pgx.QueryExecModeCacheStatement)
		defer conn.Close(ctx)
		answer["results"] = gate(ctx, conn, req.Corpus)
	default:
		samples, err := bench(ctx, req)
		must(err)
		answer["samples"] = samples
	}
	emit(answer)
}

// The mode a workload asks for, in the terms pgx states it in. `unnamed`
// describes and executes without keeping the statement; `prepared` is the
// per-connection cache, which is what pgx does by default.
func mode(name string) pgx.QueryExecMode {
	switch name {
	case "simple":
		return pgx.QueryExecModeSimpleProtocol
	case "unnamed":
		return pgx.QueryExecModeDescribeExec
	default:
		return pgx.QueryExecModeCacheStatement
	}
}

func open(ctx context.Context, c connection, m pgx.QueryExecMode) *pgx.Conn {
	config, err := pgx.ParseConfig(fmt.Sprintf(
		"host=%s port=%d dbname=%s user=%s password=%s",
		c.Host, c.Port, c.Database, c.User, c.Password,
	))
	must(err)
	config.DefaultQueryExecMode = m
	conn, err := pgx.ConnectConfig(ctx, config)
	must(err)
	return conn
}

func bench(ctx context.Context, req request) ([]float64, error) {
	w := req.Workload
	values := params(w.Params)

	if w.Mode == "concurrent" {
		workers := w.Workers
		conns := make([]*pgx.Conn, workers)
		for i := range conns {
			conns[i] = open(ctx, req.Conn, mode("prepared"))
			defer conns[i].Close(ctx)
		}
		once := func() { concurrently(ctx, conns, w.SQL, values) }
		return timed(once, w.Iterations), nil
	}

	conn := open(ctx, req.Conn, mode(w.Mode))
	defer conn.Close(ctx)
	once := func() { drain(ctx, conn, w.SQL, values) }
	return timed(once, w.Iterations), nil
}

func timed(once func(), iterations int) []float64 {
	for i := 0; i < warmup; i++ {
		once()
	}
	samples := make([]float64, 0, iterations)
	for i := 0; i < iterations; i++ {
		started := time.Now()
		once()
		samples = append(samples, float64(time.Since(started).Nanoseconds())/1000)
	}
	return samples
}

func concurrently(ctx context.Context, conns []*pgx.Conn, sql string, values []any) {
	var waiting sync.WaitGroup
	for _, conn := range conns {
		waiting.Add(1)
		go func(c *pgx.Conn) {
			defer waiting.Done()
			drain(ctx, c, sql, values)
		}(conn)
	}
	waiting.Wait()
}

// Every value is read rather than skipped: a client that decodes less is not
// faster, it is answering a different question.
func drain(ctx context.Context, conn *pgx.Conn, sql string, values []any) {
	r, err := conn.Query(ctx, sql, values...)
	must(err)
	defer r.Close()
	for r.Next() {
		_, err := r.Values()
		must(err)
	}
	must(r.Err())
}

func gate(ctx context.Context, conn *pgx.Conn, cases []corpus) []map[string]any {
	results := make([]map[string]any, 0, len(cases))
	for _, item := range cases {
		got, err := rows(ctx, conn, item.SQL)
		var value any = got
		if err != nil {
			value = map[string]string{"error": err.Error()}
		}
		encoded, _ := json.Marshal(value)
		results = append(results, map[string]any{
			"sql": item.SQL,
			"got": value,
			"ok":  bytes.Equal(compact(encoded), compact(item.Expect)),
		})
	}
	return results
}

func rows(ctx context.Context, conn *pgx.Conn, sql string) ([][]any, error) {
	r, err := conn.Query(ctx, sql)
	if err != nil {
		return nil, err
	}
	defer r.Close()
	out := [][]any{}
	for r.Next() {
		values, err := r.Values()
		if err != nil {
			return nil, err
		}
		row := make([]any, len(values))
		for i, value := range values {
			row[i] = canonical(value)
		}
		out = append(out, row)
	}
	return out, r.Err()
}

// The canonical form every runner reduces to, so that a difference in the gate
// is a difference in the client rather than in the language.
func canonical(value any) any {
	switch v := value.(type) {
	case nil:
		return nil
	case []byte:
		return "base64:" + base64.StdEncoding.EncodeToString(v)
	case time.Time:
		return "date:" + v.Format("2006-01-02")
	case pgtype.Numeric:
		return numeric(v)
	case int64:
		if v > 9007199254740991 || v < -9007199254740991 {
			return fmt.Sprintf("%d", v)
		}
		return v
	case []any:
		out := make([]any, len(v))
		for i, each := range v {
			out[i] = canonical(each)
		}
		return out
	default:
		return v
	}
}

// pgx keeps a numeric as digits and an exponent, which is the exact value the
// server sent. Rendering it by hand keeps the trailing zeros a float would drop.
func numeric(n pgtype.Numeric) any {
	if !n.Valid {
		return nil
	}
	if n.NaN {
		return "NaN"
	}
	digits := n.Int.String()
	sign := ""
	if len(digits) > 0 && digits[0] == '-' {
		sign, digits = "-", digits[1:]
	}
	if n.Exp >= 0 {
		return sign + digits + string(bytes.Repeat([]byte{'0'}, int(n.Exp)))
	}
	places := int(-n.Exp)
	for len(digits) <= places {
		digits = "0" + digits
	}
	return sign + digits[:len(digits)-places] + "." + digits[len(digits)-places:]
}

func compact(raw []byte) []byte {
	var out bytes.Buffer
	if err := json.Compact(&out, raw); err != nil {
		return raw
	}
	return out.Bytes()
}

// A parameter arrives as JSON, where 42 and 42.0 are the same thing. The
// server is not so relaxed, so an integral number is sent as an integer.
func param(raw json.RawMessage) any {
	decoder := json.NewDecoder(bytes.NewReader(raw))
	decoder.UseNumber()
	var value any
	if err := decoder.Decode(&value); err != nil {
		return nil
	}
	number, ok := value.(json.Number)
	if !ok {
		return value
	}
	if whole, err := number.Int64(); err == nil {
		return whole
	}
	float, err := number.Float64()
	must(err)
	return float
}

func params(raws []json.RawMessage) []any {
	out := make([]any, len(raws))
	for i, raw := range raws {
		out[i] = param(raw)
	}
	return out
}

func version() string {
	info, ok := debug.ReadBuildInfo()
	if !ok {
		return "unknown"
	}
	for _, dep := range info.Deps {
		if dep.Path == "github.com/jackc/pgx/v5" {
			return dep.Version
		}
	}
	return "unknown"
}

func emit(answer map[string]any) {
	encoded, err := json.Marshal(answer)
	must(err)
	fmt.Println(string(encoded))
}

func must(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(1)
	}
}
