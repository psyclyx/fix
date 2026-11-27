#!/usr/bin/env bash
# End-to-end checks for incremental evaluation (docs/incremental.md):
# `fix eval --watch` re-evaluates after edits, recomputing only what read the
# changed files; `fix eval --incremental` resumes a saved heap image and
# verifies it against the files; `:reload` in the repl sees edits to imported
# files.
#   test/e2e/incremental.sh [FIX]     (default zig-out/bin/fix)
set -u
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$here/lib.sh"
e2e_init "$@"

# wait_for <file> <substring> <count>: poll until <file> holds <count> lines
# containing <substring> (or ~10 s pass).
wait_for() {
    local file="$1" want="$2" count="$3" i
    for i in $(seq 200); do
        (($(grep -c -- "$want" "$file" 2>/dev/null || true) >= count)) && return 0
        sleep 0.05
    done
    return 1
}

# --- fix eval --watch --------------------------------------------------------

dir="$(e2e_mktemp)"
cat >"$dir/root.nix" <<'EOF'
{ a = import ./a.nix; b = builtins.readFile ./b.txt;
  big = builtins.foldl' (x: y: x + y) 0 (builtins.genList (i: i) 300000); }
EOF
echo '{ v = 1; }' >"$dir/a.nix"
printf 'one' >"$dir/b.txt"

(cd "$dir" && exec "$FIX" eval --watch --strict --no-progress root.nix >"$dir/out" 2>"$dir/err") &
watcher=$!
wait_for "$dir/err" "watching" 1
t "watch: first evaluation" '{ a = { v = 1; }; b = "one"; big = 44999850000; }' "$(cat "$dir/out")"

echo '{ v = 2; }' >"$dir/a.nix"
wait_for "$dir/err" "re-evaluated" 1
t "watch: an imported file's edit is seen" '{ a = { v = 2; }; b = "one"; big = 44999850000; }' "$(tail -n 1 "$dir/out")"
t "watch: one changed input is reported" "1 input(s) changed" "$(cat "$dir/err")"
# Only the edited import and the root that read it are recomputed; the heavy
# fold read no file and is kept.
t "watch: only the dependent work is recomputed" "2 recomputed" "$(grep re-evaluated "$dir/err" | head -n 1)"

printf 'one' >"$dir/b.txt"
sleep 0.6
t "watch: rewriting identical bytes is not a change" "1" "$(grep -c re-evaluated "$dir/err")"

printf 'two' >"$dir/b.txt"
wait_for "$dir/err" "re-evaluated" 2
t "watch: a readFile input's edit is seen" 'b = "two"' "$(tail -n 1 "$dir/out")"

echo '{ v = 3; w = import ./c.nix; }' >"$dir/a.nix"
echo '"made"' >"$dir/c.nix"
wait_for "$dir/err" "re-evaluated" 3
t "watch: a newly imported file is tracked" 'a = { v = 3; w = "made"; }' "$(tail -n 1 "$dir/out")"
echo '"remade"' >"$dir/c.nix"
wait_for "$dir/err" "re-evaluated" 4
t "watch: edits to the new file are seen" 'w = "remade"' "$(tail -n 1 "$dir/out")"

kill "$watcher" 2>/dev/null
wait "$watcher" 2>/dev/null

# --- fix eval --incremental (heap image) ---------------------------------------

dir="$(e2e_mktemp)"
cat >"$dir/root.nix" <<'EOF'
{ a = import ./a.nix; b = builtins.readFile ./b.txt;
  big = builtins.foldl' (x: y: x + y) 0 (builtins.genList (i: i) 300000); }
EOF
echo '{ v = 1; }' >"$dir/a.nix"
printf 'one' >"$dir/b.txt"
inc() { (cd "$dir" && XDG_CACHE_HOME="$dir/cache" "$FIX" eval --incremental -v --strict --no-progress root.nix 2>"$dir/err"); }

t "image: first run evaluates" '{ a = { v = 1; }; b = "one"; big = 44999850000; }' "$(inc)"
t "image: first run starts cold" "0" "$(grep -c resumed "$dir/err")"
# Wait briefly for detached save to finish and record the base image inode.
sleep 0.2
base_img="$(ls "$dir"/cache/fix/images/*/*.img 2>/dev/null | head -n 1)"
base_ino="$(stat -c %i "$base_img")"
echo '{ v = 2; }' >"$dir/a.nix"
t "image: an edit is seen after resuming" '{ a = { v = 2; }; b = "one"; big = 44999850000; }' "$(inc)"
t "image: the edit resumes the saved state" "1 changed input(s)" "$(cat "$dir/err")"
sleep 0.2
t "image: delta save preserves base inode" "$base_ino" "$(stat -c %i "$base_img")"
t "image: delta sidecar exists" "1" "$(ls "$dir"/cache/fix/images/*/*.img.delta 2>/dev/null | wc -l | tr -d ' ')"
t "image: an unchanged run resumes" '{ a = { v = 2; }; b = "one"; big = 44999850000; }' "$(inc)"
t "image: nothing changed" "0 changed input(s)" "$(cat "$dir/err")"
printf 'two' >"$dir/b.txt"
t "image: a readFile edit is seen" '{ a = { v = 2; }; b = "two"; big = 44999850000; }' "$(inc)"
rm "$dir/a.nix"
t "image: a deleted import fails like a fresh evaluation" "1" "$( (inc >/dev/null; echo $?) )"
echo '{ v = 4; }' >"$dir/a.nix"
t "image: and recovers when it returns" '{ a = { v = 4; }; b = "two"; big = 44999850000; }' "$(inc)"

# --- repl :reload ------------------------------------------------------------

dir="$(e2e_mktemp)"
echo '{ val = import ./inner.nix; }' >"$dir/lib.nix"
echo '1' >"$dir/inner.nix"
out=$(cd "$dir" && {
    printf ':l ./lib.nix\nval\nx = val + 100\nx\n'
    sleep 0.3
    echo '2' >"$dir/inner.nix"
    printf ':r\nval\nx\n'
} | "$FIX" repl --no-progress 2>/dev/null)
t "repl: :r reports the invalidated work" "1 changed file(s)" "$out"
t "repl: :r sees an imported file's edit" $'2\n102' "$out"

e2e_finish
