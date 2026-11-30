package resticjob

import (
	"bufio"
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"

	A "github.com/IBM/fp-go/v2/array"
	E "github.com/IBM/fp-go/v2/either"
	F "github.com/IBM/fp-go/v2/function"
	J "github.com/IBM/fp-go/v2/json"
	O "github.com/IBM/fp-go/v2/option"
	P "github.com/IBM/fp-go/v2/predicate"
	R "github.com/IBM/fp-go/v2/record"
	S "github.com/IBM/fp-go/v2/string"
)

// maxLineBytes caps one NDJSON line of restic output.
const maxLineBytes = 1 << 20

const (
	structSnapshot = "snapshot"
	structNode     = "node"
)

// lsEntry is one restic 0.17 `ls --json` line: a snapshot header first, then
// one node per file or directory.
type lsEntry struct {
	StructType *string `json:"struct_type"`
	ID         *string `json:"id"`
	Path       *string `json:"path"`
}

var (
	snapshotPathPattern = regexp.MustCompile(`^/[a-zA-Z0-9_/-]+$`)

	errBadPath  = errors.New("must be absolute and hold only letters, digits, underscore, hyphen, and slash")
	errNoHeader = errors.New("the stream must start with exactly one restic snapshot header")
	errBadEntry = errors.New("a line is not a restic snapshot header with an id or a node with a path")
	errNotArray = errors.New("restic snapshots output is not a JSON array")

	isSnapshotHeader = F.Flow2(entryStructType, F.Pipe1(structSnapshot, P.IsStrictEqual[string]()))
	isNode           = F.Flow2(entryStructType, F.Pipe1(structNode, P.IsStrictEqual[string]()))
	isJSONArray      = F.Bind2nd(bytes.HasPrefix, []byte("["))

	// entryValidators lists the record shapes restic 0.17 `ls --json`
	// prints; any other struct_type is malformed.
	entryValidators = map[string]P.Predicate[lsEntry]{
		structSnapshot: F.Flow2(entryID, S.IsNonEmpty),
		structNode:     F.Flow2(entryPath, O.IsSome[string]),
	}

	headIsHeader = F.Flow2(A.Head[lsEntry], O.Fold(F.Constant(false), isSnapshotHeader))
	hasOneHeader = F.Flow3(A.Filter(isSnapshotHeader), A.Size[lsEntry], F.Pipe1(1, P.IsStrictEqual[int]()))
)

func entryID(e lsEntry) string {
	return F.Pipe2(e.ID, O.FromNillable2[string], O.GetOrElse(F.Constant("")))
}

func applyPredicate(pred P.Predicate[lsEntry], e lsEntry) bool { return pred(e) }

// validEntry checks a line against the validator of its struct_type.
func validEntry(e lsEntry) bool {
	return F.Pipe2(
		entryValidators,
		R.Lookup[P.Predicate[lsEntry]](entryStructType(e)),
		O.Fold(F.Constant(false), F.Bind2nd(applyPredicate, e)),
	)
}

func entryStructType(e lsEntry) string {
	return F.Pipe2(e.StructType, O.FromNillable2[string], O.GetOrElse(F.Constant("")))
}

func entryPath(e lsEntry) O.Option[string] { return O.FromNillable2(e.Path) }

func malformed(cause error) error { return NewJobError(KindMalformedOutput, cause) }

func badPathError(p string) error { return invalidInput(fmt.Errorf("path %q %w", p, errBadPath)) }

// ValidateSnapshotPath accepts an absolute snapshot path and drops one final
// slash, so "/arangodump/db/" and "/arangodump/db" match the same entries.
func ValidateSnapshotPath(p string) E.Either[error, string] {
	return F.Pipe2(
		p,
		F.Bind2nd(strings.TrimSuffix, "/"),
		E.FromPredicate(snapshotPathPattern.MatchString, badPathError),
	)
}

// ParseSnapshotsJSON accepts only a JSON array (`restic snapshots --json`)
// and returns it trimmed.
func ParseSnapshotsJSON(raw []byte) E.Either[error, []byte] {
	trimmed := bytes.TrimSpace(raw)
	return F.Pipe3(
		trimmed,
		E.FromPredicate(isJSONArray, F.Constant1[[]byte](malformed(errNotArray))),
		E.Chain(J.Unmarshal[[]json.RawMessage]),
		E.BiMap(malformed, F.Constant1[[]json.RawMessage](trimmed)),
	)
}

// splitLines returns the non-empty lines; a line over maxLineBytes fails.
func splitLines(raw []byte) E.Either[error, []string] {
	scanner := bufio.NewScanner(bytes.NewReader(raw))
	scanner.Buffer(make([]byte, 0, 64*1024), maxLineBytes)
	lines := []string{}
	for scanner.Scan() {
		lines = append(lines, scanner.Text())
	}
	return F.Pipe2(
		E.TryCatchError(lines, scanner.Err()),
		E.MapLeft[[]string](malformed),
		E.Map[error](A.Filter(S.IsNonEmpty)),
	)
}

func decodeLine(line string) E.Either[error, lsEntry] {
	return F.Pipe3(
		[]byte(line),
		J.Unmarshal[lsEntry],
		E.MapLeft[lsEntry](malformed),
		E.Chain(E.FromPredicate(validEntry, F.Constant1[lsEntry](malformed(errBadEntry)))),
	)
}

// withinTarget is true for the target itself and anything below it, but
// not for a sibling that only shares the prefix (/db vs /db_extra).
func withinTarget(target string, p string) bool {
	return F.Pipe1(
		p,
		F.Pipe1(
			F.Pipe1(target, P.IsStrictEqual[string]()),
			P.Or(S.HasPrefix(target+"/")),
		),
	)
}

func matchingPath(target string, e lsEntry) O.Option[string] {
	return F.Pipe3(
		e,
		O.FromPredicate(isNode),
		O.Chain(entryPath),
		O.Filter(F.Bind1st(withinTarget, target)),
	)
}

func pathNotFound(target string, _ []string) error {
	return NewJobError(KindPathNotFound, fmt.Errorf("no entry at or below %s", target))
}

// FilterSnapshotPaths returns the node paths at or below targetPath from
// restic 0.17 `ls --json` output. restic exits 0 and prints only the
// snapshot header when the path is missing, so zero matches is an error.
func FilterSnapshotPaths(raw []byte, targetPath string) E.Either[error, []string] {
	return F.Pipe5(
		raw,
		splitLines,
		E.Chain(E.TraverseArray(decodeLine)),
		// The stream starts with its one snapshot header; restic prints it
		// even when the path is missing.
		E.Chain(E.FromPredicate(
			F.Pipe1(headIsHeader, P.And(hasOneHeader)),
			F.Constant1[[]lsEntry](malformed(errNoHeader)),
		)),
		E.Map[error](A.FilterMap(F.Bind1st(matchingPath, targetPath))),
		E.Chain(E.FromPredicate(A.IsNonEmpty[string], F.Bind1st(pathNotFound, targetPath))),
	)
}
