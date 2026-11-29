# Differential performance benchmark: fix vs Nix implementations.
#
# Build once, then run any suite independently:
#
#   nix-build -A bench
#   RUNS=3 ./result/bin/fix-bench torture
#   RUNS=3 ./result/bin/fix-bench realworld
#   RUNS=3 ./result/bin/fix-bench json
#
# With no suite (or with `all`), all three run into one /tmp/fix-bench.* tree.
# `TOOLS=fix,lix` selects a parameterized group plus an exact row; `/fix-.*/`
# selects by Bash ERE, and a leading `-` excludes (`TOOLS=fix,-fix-16core`).
# `WORKLOADS=...` selects workload basenames, `OUT=/path` selects the output
# directory, and `BENCH_NIX_PATH=...` overrides the pinned search path.
# Workloads themselves use <nixpkgs> / <home-manager>, so they are directly
# runnable with any suitable NIX_PATH.
{
  pkgs,
  lib,
  sources ? import ../npins,
  fix ? pkgs.callPackage ../nix/fix.nix {release = "fast";},
  nix ? pkgs.nixVersions.latest,
  detsys ? (builtins.getFlake (builtins.unsafeDiscardStringContext (toString sources.determinate-nix)))
    .packages.${pkgs.stdenv.hostPlatform.system}.nix-cli,
  lix ? pkgs.lix,
  iets ? (builtins.getFlake (builtins.unsafeDiscardStringContext (toString sources.iets)))
    .packages.${pkgs.stdenv.hostPlatform.system}.default,
}: let
  inherit (lib) optional optionals;

  nixpkgs = sources.nixpkgs;
  homeManager = pkgs.home-manager.src;
  workloads = ./workloads;

  # One row per evaluator, each in its best default configuration (fix at its
  # automatic worker count, Determinate at --eval-cores 0 = all cores). fix
  # exposes all three cache regimes explicitly: incremental (`--incremental`
  # persistent heap image, isolated via per-workload XDG_CACHE_HOME and seeded
  # once before timed runs), warm compile cache (populated by Hyperfine's
  # warmup run), and cold compile cache (wiped before every timed run).
  # @CACHE_*@ placeholders are substituted at runtime.
  fixTools = json:
    optionals (fix != null) (
      let
        base = "${fix}/bin/fix eval${
          if json
          then " --json"
          else ""
        } --strict --no-progress";
        fileArg =
          if json
          then " --file"
          else "";
      in [
        "fix (inc)|fix|${base} --incremental${fileArg}"
        "fix (warm)|fix|${base} --compile-cache-dir @CACHE_WARM@${fileArg}"
        "fix (no-gc)|fix|${base} --gc-budget 0 --compile-cache-dir @CACHE_WARM@${fileArg}"
        "fix (cold)|fix|${base} --compile-cache-dir @CACHE_COLD@${fileArg}"
      ]
    );

  # iets ships two caches: a tracing cache (full/incremental eval memoization)
  # and an IR cache (compiled-file cache, comparable to fix's compile cache).
  # Expose all three regimes to mirror fix: incremental (default tracing cache
  # enabled, seeded once before timed runs), warm IR cache (`--no-tracing-cache`
  # with persistent cache dir), and cold IR cache (wiped before every run).
  ietsTools = json:
    optionals (iets != null) (
      let
        base = "${iets}/bin/iets eval --impure --strict${
          if json
          then " --json"
          else ""
        }";
      in [
        "iets (inc)|iets|${base} --cache-dir @IETS_INC_DIR@"
        "iets (warm)|iets|${base} --no-tracing-cache --cache-dir @IETS_CACHE_WARM@"
        "iets (cold)|iets|${base} --no-tracing-cache --cache-dir @IETS_CACHE_COLD@"
      ]
    );

  detsysTools = {json ? false}:
    optionals (detsys != null) [
      (
        if json
        then "detsys|detsys|${detsys}/bin/nix eval --json --eval-cores 0 --file"
        else "detsys|detsys|${detsys}/bin/nix-instantiate --eval --strict --eval-cores 0"
      )
    ];

  scalarTools =
    fixTools false
    ++ ietsTools false
    ++ optional (nix != null) "nix|nix|${nix}/bin/nix-instantiate --eval --strict"
    ++ optional (lix != null) "lix|lix|${lix}/bin/nix-instantiate --eval --strict"
    ++ detsysTools {};

  tortureTools = scalarTools;

  realworldTools = scalarTools;

  # JSON workloads return wide trees of independent values. `nix eval --json`
  # is the path on which Determinate performs parallel deep forcing.
  jsonTools =
    fixTools true
    ++ ietsTools true
    ++ optional (nix != null) "nix|nix|${nix}/bin/nix eval --json --file"
    ++ optional (lix != null) "lix|lix|${lix}/bin/nix eval --json --file"
    ++ detsysTools {json = true;};

  # Human-readable identity of a store path for the provenance record:
  # the name without the 32-char /nix/store hash prefix and its dash.
  strippedName = path: builtins.substring 33 (-1) (baseNameOf (toString path));
  # The npins channel pin carries the nixpkgs release identity in its URL
  # (the fetched store path is just "source").
  nixpkgsPinLabel = let
    pin = (builtins.fromJSON (builtins.readFile ../npins/sources.json)).pins.nixpkgs;
  in
    pin.url or (strippedName nixpkgs);

  shellArray = tools: builtins.concatStringsSep " " (map lib.escapeShellArg tools);
  plotPython = pkgs.python3.withPackages (ps: [ps.matplotlib]);
  reclaimMemoryAsRoot = pkgs.writeShellScript "fix-bench-reclaim-memory-root" ''
    set -euo pipefail

    if [[ "$EUID" -ne 0 ]]; then
      echo "fix-bench memory preparation must run as root" >&2
      exit 1
    fi
    if [[ ! -w /proc/sys/vm/drop_caches || ! -w /proc/sys/vm/compact_memory ]]; then
      echo "fix-bench memory preparation requires Linux VM sysctls" >&2
      exit 1
    fi

    hugepages_min_available="$1"
    huge_dir=/sys/kernel/mm/hugepages/hugepages-2048kB

    if [[ -r "$huge_dir/nr_hugepages" && -r "$huge_dir/free_hugepages" && -r "$huge_dir/resv_hugepages" ]]; then
      huge_total="$(<"$huge_dir/nr_hugepages")"
      if (( huge_total > 0 )); then
        huge_free="$(<"$huge_dir/free_hugepages")"
        huge_reserved="$(<"$huge_dir/resv_hugepages")"
        huge_available=$((huge_free - huge_reserved))
        if (( huge_available < hugepages_min_available )); then
          echo "fix-bench needs $hugepages_min_available available 2 MB huge pages; found $huge_available ($huge_free free, $huge_reserved reserved)" >&2
          echo "free hugetlb capacity or lower HUGETLB_MIN_AVAILABLE before recording results" >&2
          exit 1
        fi
      fi
    fi

    # Release clean page-cache/slab pages, then coalesce the resulting free
    # pages so every run starts with the same opportunity to obtain THPs.
    # Persistent HugeTLB pages are a shared system pool and remain untouched.
    ${pkgs.coreutils}/bin/sync
    printf '3\n' > /proc/sys/vm/drop_caches
    printf '1\n' > /proc/sys/vm/compact_memory
  '';
  prepareMemory = pkgs.writeShellScript "fix-bench-prepare-memory" ''
    set -euo pipefail
    exec sudo ${reclaimMemoryAsRoot} "$@"
  '';
  # Per-run preparation for the cold compile-cache lane: the usual memory
  # reclaim (when enabled), then wipe the lane's cache directory so every
  # timed run pays the full parse + compile cost.
  prepareCold = pkgs.writeShellScript "fix-bench-prepare-cold" ''
    set -euo pipefail
    reclaim="$1"
    hugetlb_min="$2"
    dir="$3"
    if [[ "$reclaim" == 1 ]]; then
      sudo ${reclaimMemoryAsRoot} "$hugetlb_min"
    fi
    rm -rf -- "$dir"
  '';
  # Per-run preparation for `nixos-edit`: wait for any detached incremental
  # delta writer to finish, mutate networking.hostName to a fresh value,
  # optionally wipe a cold cache dir, then reclaim memory when enabled.
  # Use `-` for unused optional paths to avoid empty-arg quoting issues under
  # hyperfine --shell=none.
  prepareEdit = pkgs.writeShellScript "fix-bench-prepare-edit" ''
    set -euo pipefail
    reclaim="$1"
    hugetlb_min="$2"
    edit_file="$3"
    seq_file="$4"
    wipe_dir="$5"
    lock_dir="$6"
    if [[ "$lock_dir" != "-" && -d "$lock_dir" ]]; then
      for lock in "$lock_dir"/*.lock; do
        [[ -e "$lock" ]] || continue
        ${pkgs.util-linux}/bin/flock -s "$lock" true
      done
    fi
    n=0
    if [[ -r "$seq_file" ]]; then
      n="$(<"$seq_file")"
    fi
    n=$((n + 1))
    printf '%d\n' "$n" > "$seq_file"
    tmp="$edit_file.tmp.$$"
    ${pkgs.gnused}/bin/sed "s/networking\\.hostName = \"[^\"]*\";/networking.hostName = \"fix-bench-edit-$n\";/" "$edit_file" > "$tmp"
    if ${pkgs.diffutils}/bin/cmp -s "$edit_file" "$tmp"; then
      rm -f -- "$tmp"
      echo "fix-bench: failed to mutate networking.hostName in $edit_file" >&2
      exit 1
    fi
    mv -f -- "$tmp" "$edit_file"
    if [[ "$wipe_dir" != "-" ]]; then
      rm -rf -- "$wipe_dir"
    fi
    if [[ "$reclaim" == 1 ]]; then
      sudo ${reclaimMemoryAsRoot} "$hugetlb_min"
    fi
  '';
in
  pkgs.writeShellApplication {
    name = "fix-bench";
    runtimeInputs = [
      pkgs.hyperfine
      pkgs.coreutils
      pkgs.gawk
      plotPython
    ];
    text = ''
      usage() {
        cat <<'EOF'
      usage: fix-bench [all|torture|realworld|json ...]

      environment:
        RUNS=N              measured runs per command (default: 5)
        WARMUP=N            warmup runs per command (default: 1)
        RECLAIM_MEMORY=0    skip per-run cache reclaim and memory compaction
        HUGETLB_MIN_AVAILABLE=N
                            minimum unreserved free 2 MB pages when a pool is
                            configured (default: 1024; 0 disables the check)
        OUT=DIR             output directory (default: /tmp/fix-bench.XXXXXX)
        TOOLS=RULE,...      select evaluator rows: group, exact name, or /Bash ERE/;
                            prefix a rule with - to exclude it. If every rule
                            is negative, all tools start included.
                            Default rows: fix (inc), iets (inc), fix (warm),
                            fix (no-gc), fix (cold), iets (warm), iets (cold),
                            nix, lix, detsys — every tool in its best default
                            configuration, with incremental, GC-off
                            (`--gc-budget 0`), and compile/IR cache regimes made
                            explicit (inc is seeded once before timed runs; cold
                            is wiped before every timed run).
                            Groups: fix, iets, detsys
                            Examples: TOOLS=fix,iets,lix
                                      TOOLS='fix (inc)','fix (warm)',detsys
                                      TOOLS=-lix
        WORKLOADS=a,b,c     include only these workload names
                            (realworld adds all-configs: every config on one
                            command line, and nixos-edit: single-line hostName
                            edit between every run)
        BENCH_NIX_PATH=...  override the pinned benchmark NIX_PATH
      EOF
      }

      if [[ "''${1:-}" == "--help" || "''${1:-}" == "-h" ]]; then
        usage
        exit 0
      fi

      runs="''${RUNS:-5}"
      warmup="''${WARMUP:-1}"
      reclaim_memory="''${RECLAIM_MEMORY:-1}"
      hugetlb_min_available="''${HUGETLB_MIN_AVAILABLE:-1024}"
      if [[ ! "$hugetlb_min_available" =~ ^[0-9]+$ ]]; then
        echo "invalid HUGETLB_MIN_AVAILABLE value: $hugetlb_min_available (expected a non-negative page count)" >&2
        exit 2
      fi
      # Preparation before every timed run: memory reclaim for all rows, plus
      # a cache wipe for the cold compile-cache lane. hyperfine takes one
      # --prepare per command, so these are built per row in the suite loop.
      reclaim_flag=0
      base_prepare=true
      case "$reclaim_memory" in
        1|true|yes)
          if ! command -v sudo >/dev/null; then
            echo "RECLAIM_MEMORY requires sudo in PATH (or set RECLAIM_MEMORY=0)" >&2
            exit 1
          fi
          echo "authorizing per-run memory reclaim with sudo"
          sudo -v
          reclaim_flag=1
          base_prepare="${prepareMemory} $hugetlb_min_available"
          ;;
        0|false|no)
          ;;
        *)
          echo "invalid RECLAIM_MEMORY value: $reclaim_memory (expected 0 or 1)" >&2
          exit 2
          ;;
      esac
      if [[ -n "''${OUT:-}" ]]; then
        out="$OUT"
        mkdir -p "$out"
      else
        out="$(mktemp -d /tmp/fix-bench.XXXXXX)"
      fi
      # The fix cache lanes are run scratch, not results — keep them out of
      # the (committed) output tree.
      cache_scratch="$(mktemp -d /tmp/fix-bench-cache.XXXXXX)"
      trap 'rm -rf -- "$cache_scratch"' EXIT
      warm_cache_dir="$cache_scratch/warm"
      cold_cache_dir="$cache_scratch/cold"
      iets_warm_cache_dir="$cache_scratch/iets-warm"
      iets_cold_cache_dir="$cache_scratch/iets-cold"
      edit_file="$cache_scratch/nixos-edit.nix"
      edit_seq="$cache_scratch/nixos-edit.seq"
      cold_prepare="${prepareCold} $reclaim_flag $hugetlb_min_available $cold_cache_dir"
      iets_cold_prepare="${prepareCold} $reclaim_flag $hugetlb_min_available $iets_cold_cache_dir"

      pinned_nix_path=${lib.escapeShellArg "nixpkgs=${nixpkgs}:home-manager=${homeManager}"}
      export NIX_PATH="''${BENCH_NIX_PATH:-$pinned_nix_path}"

      # Every result tree records when, on what, and against which inputs it
      # was measured — numbers without provenance are not publishable.
      if [[ -r /proc/cpuinfo ]]; then
        cpu_model="$(awk -F': ' '/^model name/ {print $2; exit}' /proc/cpuinfo)"
      else
        cpu_model="$(sysctl -n machdep.cpu.brand_string 2>/dev/null || echo unknown)"
      fi
      if [[ -r /proc/meminfo ]]; then
        mem_total="$(awk '/^MemTotal/ {printf "%.0f GiB", $2 / 1048576}' /proc/meminfo)"
      else
        mem_total="$(sysctl -n hw.memsize 2>/dev/null | awk '{printf "%.0f GiB", $1 / 1073741824}' || echo unknown)"
      fi
      {
        echo "# Benchmark provenance"
        echo
        echo "- date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "- fix commit: ''${FIX_BENCH_COMMIT:-unknown (run via ./bench/run to record it)}"
        echo "- cpu: $cpu_model ($(nproc) cores)"
        echo "- memory: $mem_total"
        echo "- kernel: $(uname -srm)"
        echo "- runs: $runs measured, $warmup warmup, memory reclaim: $reclaim_memory"
        echo "- fix: ${strippedName fix}"
        ${lib.optionalString (iets != null) ''echo "- iets: ${strippedName iets}"''}
        ${lib.optionalString (nix != null) ''echo "- nix: ${strippedName nix}"''}
        ${lib.optionalString (lix != null) ''echo "- lix: ${strippedName lix}"''}
        ${lib.optionalString (detsys != null) ''echo "- detsys: ${strippedName detsys}"''}
        echo "- nixpkgs pin: ${nixpkgsPinLabel}"
        echo "- home-manager pin: ${strippedName homeManager}"
      } > "$out/provenance.md"
      echo "provenance: $out/provenance.md"

      if [[ "$#" -eq 0 || "''${1:-}" == "all" ]]; then
        suites=(torture realworld json)
      else
        suites=("$@")
      fi
      all_json_files=()

      tool_rules=()
      tool_has_include=0

      trim_tool_rule() {
        trimmed_tool_rule="$1"
        trimmed_tool_rule="''${trimmed_tool_rule#"''${trimmed_tool_rule%%[![:space:]]*}"}"
        trimmed_tool_rule="''${trimmed_tool_rule%"''${trimmed_tool_rule##*[![:space:]]}"}"
      }

      tool_rule_is_regex() {
        local selector="$1"
        [[ "''${#selector}" -ge 2 && "$selector" == /*/ ]]
      }

      tool_rule_regex() {
        local selector="$1"
        selector="''${selector#/}"
        printf '%s' "''${selector%/}"
      }

      validate_tool_rule() {
        local selector="$1"
        if [[ "$selector" == /* || "$selector" == */ ]]; then
          if ! tool_rule_is_regex "$selector"; then
            echo "invalid TOOLS regex rule (expected /ERE/): $selector" >&2
            exit 2
          fi
          local regex
          regex="$(tool_rule_regex "$selector")"
          set +e
          [[ "" =~ $regex ]]
          local status=$?
          set -e
          if [[ "$status" -eq 2 ]]; then
            echo "invalid TOOLS regular expression: $selector" >&2
            exit 2
          fi
        fi
      }

      if [[ -n "''${TOOLS:-}" ]]; then
        IFS=',' read -r -a tool_rules <<< "$TOOLS"
        for i in "''${!tool_rules[@]}"; do
          trim_tool_rule "''${tool_rules[$i]}"
          rule="$trimmed_tool_rule"
          if [[ -z "$rule" ]]; then
            echo "TOOLS contains an empty rule" >&2
            exit 2
          fi
          tool_rules[i]="$rule"
          selector="''${rule#-}"
          if [[ -z "$selector" ]]; then
            echo "TOOLS contains an empty exclusion rule" >&2
            exit 2
          fi
          if [[ "$rule" != -* ]]; then
            tool_has_include=1
          fi
          validate_tool_rule "$selector"
        done
      fi

      tool_rule_matches() {
        local name="$1"
        local group="$2"
        local selector="$3"
        if tool_rule_is_regex "$selector"; then
          local regex
          regex="$(tool_rule_regex "$selector")"
          [[ "$name" =~ $regex || "$group" =~ $regex ]]
        else
          [[ "$name" == "$selector" || "$group" == "$selector" ]]
        fi
      }

      tool_selected() {
        local name="$1"
        local group="$2"
        local rule selector
        local included=1
        if [[ "$tool_has_include" -eq 1 ]]; then
          included=0
        fi
        for rule in "''${tool_rules[@]}"; do
          selector="''${rule#-}"
          if tool_rule_matches "$name" "$group" "$selector"; then
            if [[ "$rule" == -* ]]; then
              return 1
            fi
            included=1
          fi
        done
        [[ "$included" -eq 1 ]]
      }

      workload_selected() {
        local name="$1"
        [[ -z "''${WORKLOADS:-}" ]] || [[ ",''${WORKLOADS}," == *",$name,"* ]]
      }

      for suite in "''${suites[@]}"; do
        case "$suite" in
          torture)
            workload_dir=${workloads}/torture
            tools=( ${shellArray tortureTools} )
            ${lib.optionalString (fix != null) "fix_inc_flags=(--strict --no-progress --incremental)"}
            ${lib.optionalString (iets != null) "iets_inc_flags=(--impure --strict)"}
            ;;
          realworld)
            workload_dir=${workloads}/realworld
            tools=( ${shellArray realworldTools} )
            ${lib.optionalString (fix != null) "fix_inc_flags=(--strict --no-progress --incremental)"}
            ${lib.optionalString (iets != null) "iets_inc_flags=(--impure --strict)"}
            ;;
          json)
            workload_dir=${workloads}/json
            tools=( ${shellArray jsonTools} )
            ${lib.optionalString (fix != null) "fix_inc_flags=(--json --strict --no-progress --incremental --file)"}
            ${lib.optionalString (iets != null) "iets_inc_flags=(--impure --strict --json)"}
            ;;
          *)
            echo "unknown benchmark suite: $suite" >&2
            usage >&2
            exit 2
            ;;
        esac

        suite_out="$out/$suite"
        mkdir -p "$suite_out"
        echo "== suite: $suite =="

        ran=0
        json_files=()

        run_workload() {
          local mode="$1"
          local name="$2"
          shift 2
          echo "-- $name --"
          local fix_inc_dir="$cache_scratch/fix-inc/$suite-$name"
          local iets_inc_dir="$cache_scratch/iets-inc/$suite-$name"
          rm -rf -- "$fix_inc_dir" "$iets_inc_dir"
          ${lib.optionalString (fix != null) "local seed_fix_inc=0"}
          ${lib.optionalString (iets != null) "local seed_iets_inc=0"}
          local args=() prepare_flags=() tool label tool_fields group cmd
          for tool in "''${tools[@]}"; do
            label="''${tool%%|*}"
            tool_fields="''${tool#*|}"
            group="''${tool_fields%%|*}"
            tool_selected "$label" "$group" || continue
            # iets eval accepts a single positional file (passing multiple
            # silently evaluates only the last), so skip it on multi-file lanes.
            if [[ "$group" == "iets" && "$#" -gt 1 ]]; then
              continue
            fi
            cmd="''${tool_fields#*|} $*"
            cmd="''${cmd//@CACHE_WARM@/$warm_cache_dir}"
            cmd="''${cmd//@IETS_CACHE_WARM@/$iets_warm_cache_dir}"
            cmd="''${cmd//@IETS_INC_DIR@/$iets_inc_dir}"
            ${lib.optionalString (fix != null) ''if [[ "$label" == "fix (inc)" ]]; then seed_fix_inc=1; fi''}
            ${lib.optionalString (iets != null) ''if [[ "$label" == "iets (inc)" ]]; then seed_iets_inc=1; fi''}
            if [[ "$mode" == "edit" ]]; then
              if [[ "$cmd" == *@CACHE_COLD@* ]]; then
                cmd="''${cmd//@CACHE_COLD@/$cold_cache_dir}"
                prepare_flags+=(--prepare "${prepareEdit} $reclaim_flag $hugetlb_min_available $edit_file $edit_seq $cold_cache_dir -")
              elif [[ "$cmd" == *@IETS_CACHE_COLD@* ]]; then
                cmd="''${cmd//@IETS_CACHE_COLD@/$iets_cold_cache_dir}"
                prepare_flags+=(--prepare "${prepareEdit} $reclaim_flag $hugetlb_min_available $edit_file $edit_seq $iets_cold_cache_dir -")
              elif [[ "$label" == "fix (inc)" ]]; then
                prepare_flags+=(--prepare "${prepareEdit} $reclaim_flag $hugetlb_min_available $edit_file $edit_seq - $fix_inc_dir/fix/images")
              else
                prepare_flags+=(--prepare "${prepareEdit} $reclaim_flag $hugetlb_min_available $edit_file $edit_seq - -")
              fi
            else
              if [[ "$cmd" == *@CACHE_COLD@* ]]; then
                cmd="''${cmd//@CACHE_COLD@/$cold_cache_dir}"
                prepare_flags+=(--prepare "$cold_prepare")
              elif [[ "$cmd" == *@IETS_CACHE_COLD@* ]]; then
                cmd="''${cmd//@IETS_CACHE_COLD@/$iets_cold_cache_dir}"
                prepare_flags+=(--prepare "$iets_cold_prepare")
              else
                prepare_flags+=(--prepare "$base_prepare")
              fi
            fi
            args+=(-n "$label" "$cmd")
          done

          if [[ "''${#args[@]}" -eq 0 ]]; then
            if [[ "$#" -gt 1 ]]; then
              echo "skipping $name (no selected tool supports multi-file evaluation)"
              return
            fi
            echo "no tools selected for $suite" >&2
            exit 2
          fi

          ${lib.optionalString (fix != null) ''
            if [[ "$seed_fix_inc" -eq 1 ]]; then
              FIX_INC_SYNC_SAVE=1 XDG_CACHE_HOME="$fix_inc_dir" \
                ${fix}/bin/fix eval "''${fix_inc_flags[@]}" "$@" >/dev/null
            fi
          ''}
          ${lib.optionalString (iets != null) ''
            if [[ "$seed_iets_inc" -eq 1 ]]; then
              ${iets}/bin/iets eval "''${iets_inc_flags[@]}" \
                --cache-dir "$iets_inc_dir" "$@" >/dev/null
            fi
          ''}

          XDG_CACHE_HOME="$fix_inc_dir" \
            hyperfine --shell=none --warmup "$warmup" --runs "$runs" \
            "''${prepare_flags[@]}" \
            --export-json "$suite_out/$name.json" \
            --export-markdown "$suite_out/$name.md" \
            "''${args[@]}"
          rm -rf -- "$fix_inc_dir" "$iets_inc_dir"
          json_files+=("$suite_out/$name.json")
          all_json_files+=("$suite_out/$name.json")
          ran=1
        }

        suite_files=()
        for f in "$workload_dir"/*.nix; do
          suite_files+=("$f")
          name="$(basename "$f" .nix)"
          workload_selected "$name" || continue
          run_workload static "$name" "$f"
        done

        # The whole suite passed on ONE command line: independent top-level
        # evaluations that a parallel evaluator can overlap. Scalar rows
        # only — the json rows take exactly one --file argument.
        if [[ "$suite" == realworld ]] && workload_selected all-configs; then
          run_workload static all-configs "''${suite_files[@]}"
        fi

        # Real edit propagation: a mutable copy of nixos-minimal whose
        # networking.hostName changes to a fresh value before every single run.
        if [[ "$suite" == realworld ]] && workload_selected nixos-edit; then
          cp "${workloads}/realworld/nixos-minimal.nix" "$edit_file"
          chmod u+w "$edit_file"
          rm -f -- "$edit_seq"
          run_workload edit nixos-edit "$edit_file"
        fi

        if [[ "$ran" -eq 1 ]]; then
          python3 ${./render.py} \
            --suite "$suite" \
            --output-dir "$suite_out" \
            "''${json_files[@]}"
        else
          echo "no workloads selected for $suite" >&2
          exit 2
        fi
        echo
      done

      unified_stem="summary"
      memory_stem="memory"
      if [[ -n "''${FIX_BENCH_COMMIT:-}" && "$FIX_BENCH_COMMIT" != unknown ]]; then
        unified_stem="summary-$FIX_BENCH_COMMIT"
        memory_stem="memory-$FIX_BENCH_COMMIT"
      fi
      rm -f -- "$out"/summary*.png "$out"/summary*.svg "$out"/memory*.png "$out"/memory*.svg
      python3 ${./render.py} \
        --suite "all selected suites" \
        --unified \
        --stem "$unified_stem" \
        --memory-stem "$memory_stem" \
        --output-dir "$out" \
        "''${all_json_files[@]}"

      echo "benchmark results: $out"
      echo "unified charts:"
      find "$out" -mindepth 1 -maxdepth 1 \( -name 'summary*' -o -name 'memory*' \) -print | sort
      echo "suite charts:"
      find "$out" -mindepth 2 -maxdepth 2 \( -name 'summary*' -o -name 'memory*' \) -print | sort
    '';
  }
