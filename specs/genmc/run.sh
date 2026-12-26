#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/../.." && pwd)"
ATOMICS_DIR="${ROOT_DIR}/Sources/Core/CPhaslitAtomics"

DEFAULT_MODELS=("rc11" "imm")
MODELS=()
SUITE_FILTER=""
COMPILE_CHECK=0

usage() {
  cat <<'EOF'
Usage: specs/genmc/run.sh [options]

Runs GenMC weak memory model verification against C11 harnesses under
specs/genmc/, staging unmodified and mutated copies of CPhaslitAtomics in a
temporary directory so production sources stay free of verification macros.

Options:
  --model MODEL     Memory model to verify (repeatable or comma-separated;
                    default: rc11, imm). Supported: sc, tso, ra, rc11, arm8, imm.
  --suite SUBSTR    Only verify suites whose name contains SUBSTR.
  --compile-check   Compile all safety and mutated variants with clang
                    (-std=c11 -Wall -Wextra -Werror -pthread) and run safety
                    binaries without invoking GenMC.
  -h, --help        Show this help message.
EOF
}

is_supported_model() {
  case "$1" in
  sc | tso | ra | rc11 | arm8 | imm) return 0 ;;
  *) return 1 ;;
  esac
}

add_models() {
  local raw="$1"
  local item=""
  local lowered=""
  IFS=',' read -r -a items <<<"${raw}"
  if [[ "${#items[@]}" -eq 0 ]]; then
    echo "Error: --model must not be empty." >&2
    exit 2
  fi
  for item in "${items[@]}"; do
    item="${item#"${item%%[![:space:]]*}"}"
    item="${item%"${item##*[![:space:]]}"}"
    [[ -z "${item}" ]] && continue
    lowered="$(printf '%s' "${item}" | tr '[:upper:]' '[:lower:]')"
    if ! is_supported_model "${lowered}"; then
      echo "Error: Unsupported memory model '${item}'. Expected one of: sc, tso, ra, rc11, arm8, imm." >&2
      exit 2
    fi
    if [[ "${#MODELS[@]}" -eq 0 ]]; then
      MODELS+=("${lowered}")
    else
      local seen=0
      local existing=""
      for existing in "${MODELS[@]}"; do
        if [[ "${existing}" == "${lowered}" ]]; then
          seen=1
          break
        fi
      done
      if [[ "${seen}" -eq 0 ]]; then
        MODELS+=("${lowered}")
      fi
    fi
  done
  if [[ "${#MODELS[@]}" -eq 0 ]]; then
    echo "Error: --model must not be empty." >&2
    exit 2
  fi
}

while [[ "$#" -gt 0 ]]; do
  case "$1" in
  --model)
    if [[ "$#" -lt 2 ]]; then
      echo "Error: --model requires a value." >&2
      exit 2
    fi
    add_models "$2"
    shift 2
    ;;
  --model=*)
    add_models "${1#--model=}"
    shift
    ;;
  --suite)
    if [[ "$#" -lt 2 ]]; then
      echo "Error: --suite requires a value." >&2
      exit 2
    fi
    SUITE_FILTER="$2"
    shift 2
    ;;
  --suite=*)
    SUITE_FILTER="${1#--suite=}"
    shift
    ;;
  --compile-check)
    COMPILE_CHECK=1
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    echo "Error: Unknown argument: $1" >&2
    exit 2
    ;;
  esac
done

if [[ "${#MODELS[@]}" -eq 0 ]]; then
  MODELS=("${DEFAULT_MODELS[@]}")
fi

if [[ "${COMPILE_CHECK}" -eq 0 ]]; then
  if ! command -v genmc >/dev/null 2>&1; then
    echo "Error: 'genmc' was not found in PATH. Run inside the GenMC container or pass --compile-check." >&2
    exit 1
  fi
else
  if ! command -v clang >/dev/null 2>&1; then
    echo "Error: 'clang' was not found in PATH." >&2
    exit 1
  fi
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/phaslit-genmc.XXXXXX")"
trap 'rm -rf "${WORK_DIR}"' EXIT

mutate_function() {
  local src="$1"
  local dst="$2"
  local func_name="$3"
  local old_str="$4"
  local new_str="$5"

  FUNC_NAME="${func_name}" OLD_STR="${old_str}" NEW_STR="${new_str}" awk '
    BEGIN {
      fn = ENVIRON["FUNC_NAME"]
      old_s = ENVIRON["OLD_STR"]
      new_s = ENVIRON["NEW_STR"]
      old_len = length(old_s)
      state = 0
      paren_depth = 0
      brace_depth = 0
      found_fn = 0
      matches = 0
    }
    function count_char(s, ch,    i, c, n) {
      n = 0
      for (i = 1; i <= length(s); i++) {
        if (substr(s, i, 1) == ch) {
          n++
        }
      }
      return n
    }
    function strip_line_comment(s,    p) {
      p = index(s, "//")
      if (p > 0) {
        return substr(s, 1, p - 1)
      }
      return s
    }
    {
      line = $0
      code = strip_line_comment(line)

      if (state == 0) {
        if (match(code, "(^|[^A-Za-z0-9_])" fn "[[:space:]]*\\(")) {
          # Ignore matches inside line comments; scan from the opening paren.
          tail = substr(code, RSTART + RLENGTH - 1)
          paren_depth = count_char(tail, "(") - count_char(tail, ")")
          state = 1
          if (paren_depth == 0) {
            bpos = index(tail, "{")
            spos = index(tail, ";")
            if (spos > 0 && (bpos == 0 || spos < bpos)) {
              state = 0
            } else if (bpos > 0) {
              found_fn = 1
              state = 2
              body_tail = substr(tail, bpos)
              brace_depth = count_char(body_tail, "{") - count_char(body_tail, "}")
              if (brace_depth == 0) {
                state = 3
              }
            }
          }
        }
        print line
        next
      }

      if (state == 1) {
        if (paren_depth > 0) {
          paren_depth += count_char(code, "(") - count_char(code, ")")
        }
        if (paren_depth <= 0) {
          bpos = index(code, "{")
          spos = index(code, ";")
          if (spos > 0 && (bpos == 0 || spos < bpos)) {
            state = 0
          } else if (bpos > 0) {
            found_fn = 1
            state = 2
            body_tail = substr(code, bpos)
            brace_depth = count_char(body_tail, "{") - count_char(body_tail, "}")
            if (brace_depth == 0) {
              state = 3
            }
          }
        }
        print line
        next
      }

      if (state == 2) {
        rem = line
        out = ""
        while ((pos = index(rem, old_s)) > 0) {
          matches++
          out = out substr(rem, 1, pos - 1) new_s
          rem = substr(rem, pos + old_len)
        }
        print out rem

        brace_depth += count_char(code, "{") - count_char(code, "}")
        if (brace_depth == 0) {
          state = 3
        }
        next
      }

      print line
    }
    END {
      if (found_fn != 1) {
        printf("Error: Function definition %s not found.\n", fn) > "/dev/stderr"
        exit 1
      }
      if (matches != 1) {
        printf("Error: Mutation in %s expected exactly 1 match for %s, found %d.\n", fn, old_s, matches) > "/dev/stderr"
        exit 1
      }
    }
  ' "${src}" >"${dst}"
}

TOTAL_RUNS=0
TOTAL_VARIANTS=0
MATCHED_SUITES=0
CURRENT_SUITE_MATCHED=0

stage_case() {
  local stage_dir="$1"
  mkdir -p "${stage_dir}"
  cp "${ATOMICS_DIR}/phaslit_atomics.c" "${stage_dir}/phaslit_atomics.c"
  cp "${ATOMICS_DIR}/include/phaslit_atomics.h" "${stage_dir}/phaslit_atomics.h"
}

run_case() {
  local suite="$1"
  local case_name="$2"
  local harness="$3"
  local expected_re="$4"
  local func_name="$5"
  local old_str="$6"
  local new_str="$7"

  local stage_dir="${WORK_DIR}/${suite}-${case_name}"
  local harness_path="${SCRIPT_DIR}/${harness}"
  local output=""
  local rc=0
  local model=""

  stage_case "${stage_dir}"
  if [[ -n "${func_name}" ]]; then
    mutate_function \
      "${ATOMICS_DIR}/phaslit_atomics.c" \
      "${stage_dir}/phaslit_atomics.c" \
      "${func_name}" \
      "${old_str}" \
      "${new_str}"
  fi

  TOTAL_VARIANTS=$((TOTAL_VARIANTS + 1))

  if [[ "${COMPILE_CHECK}" -eq 1 ]]; then
    local exe="${stage_dir}/harness.out"
    clang -std=c11 -Wall -Wextra -Werror -pthread "-I${stage_dir}" "${harness_path}" -o "${exe}"
    if [[ -z "${expected_re}" ]]; then
      "${exe}"
    fi
    echo "OK [compile-check]: ${suite} [${case_name}]"
    return 0
  fi

  for model in "${MODELS[@]}"; do
    echo "Verifying ${suite} [${case_name}] (${model})..."
    rc=0
    output="$(genmc "--${model}" --disable-estimation --disable-mm-detector -- "-I${stage_dir}" -std=c11 "${harness_path}" 2>&1)" || rc=$?

    if [[ -z "${expected_re}" ]]; then
      if [[ "${rc}" -ne 0 ]] || ! grep -Fq "No errors were detected" <<<"${output}"; then
        echo "Error: GenMC failed for ${suite} [${case_name}] (${model}) (exit=${rc}):" >&2
        printf '%s\n' "${output}" >&2
        exit 1
      fi
    else
      if [[ "${rc}" -ne 42 ]]; then
        echo "Error: GenMC did not report verification error (expected exit 42) for ${suite} [${case_name}] (${model}) (exit=${rc}):" >&2
        printf '%s\n' "${output}" >&2
        exit 1
      fi
      if ! grep -Eq "${expected_re}" <<<"${output}"; then
        echo "Error: GenMC reported exit 42 for ${suite} [${case_name}] (${model}), but output lacked expected error (${expected_re}):" >&2
        printf '%s\n' "${output}" >&2
        exit 1
      fi
    fi

    TOTAL_RUNS=$((TOTAL_RUNS + 1))
  done
}

should_run_suite() {
  local suite="$1"
  if [[ -n "${SUITE_FILTER}" && "${suite}" != *"${SUITE_FILTER}"* ]]; then
    CURRENT_SUITE_MATCHED=0
    return 1
  fi
  CURRENT_SUITE_MATCHED=1
  MATCHED_SUITES=$((MATCHED_SUITES + 1))
  return 0
}

run_safety() {
  local suite="$1"
  local harness="$2"
  [[ "${CURRENT_SUITE_MATCHED}" -eq 1 ]] || return 0
  run_case "${suite}" "safety" "${harness}" "" "" "" ""
}

run_buggy() {
  local suite="$1"
  local case_name="$2"
  local harness="$3"
  local func_name="$4"
  local old_str="$5"
  local new_str="$6"
  local expected_re="$7"
  [[ "${CURRENT_SUITE_MATCHED}" -eq 1 ]] || return 0
  run_case "${suite}" "${case_name}" "${harness}" "${expected_re}" "${func_name}" "${old_str}" "${new_str}"
}

if should_run_suite "seqlock_param"; then
  run_safety "seqlock_param" "seqlock_param_harness.c"
  run_buggy "seqlock_param" "buggy-writer-drop-release-fence" "seqlock_param_harness.c" \
    "phaslit_atomic_param_store" \
    "atomic_thread_fence(memory_order_release);" \
    "/* mutated: release fence removed */" \
    "Safety violation"
  run_buggy "seqlock_param" "buggy-reader-drop-acquire-fence" "seqlock_param_harness.c" \
    "phaslit_atomic_param_try_load" \
    "atomic_thread_fence(memory_order_acquire);" \
    "/* mutated: acquire fence removed */" \
    "Safety violation"
  run_buggy "seqlock_param" "buggy-writer-relaxed-publish" "seqlock_param_harness.c" \
    "phaslit_atomic_param_store" \
    "atomic_store_explicit(&block->sequence, seq + 2ULL, memory_order_release);" \
    "atomic_store_explicit(&block->sequence, seq + 2ULL, memory_order_relaxed);" \
    "Safety violation"
  run_buggy "seqlock_param" "buggy-reader-relaxed-load" "seqlock_param_harness.c" \
    "phaslit_atomic_param_try_load" \
    "uint64_t s1 = atomic_load_explicit(&block->sequence, memory_order_acquire);" \
    "uint64_t s1 = atomic_load_explicit(&block->sequence, memory_order_relaxed);" \
    "Safety violation"
fi

if should_run_suite "seqlock_latency"; then
  run_safety "seqlock_latency" "seqlock_latency_harness.c"
  run_buggy "seqlock_latency" "buggy-writer-drop-release-fence" "seqlock_latency_harness.c" \
    "phaslit_atomic_latency_store" \
    "atomic_thread_fence(memory_order_release);" \
    "/* mutated: release fence removed */" \
    "Safety violation"
fi

if should_run_suite "triple_buffer"; then
  run_safety "triple_buffer" "triple_buffer_harness.c"
  run_buggy "triple_buffer" "buggy-publish-relaxed" "triple_buffer_harness.c" \
    "phaslit_triple_buffer_publish" \
    "memory_order_acq_rel" \
    "memory_order_relaxed" \
    "Non-atomic race|Safety violation"
  run_buggy "triple_buffer" "buggy-consume-relaxed" "triple_buffer_harness.c" \
    "phaslit_triple_buffer_try_consume" \
    "memory_order_acq_rel" \
    "memory_order_relaxed" \
    "Non-atomic race|Safety violation"
  run_buggy "triple_buffer" "buggy-consume-acquire-only" "triple_buffer_harness.c" \
    "phaslit_triple_buffer_try_consume" \
    "memory_order_acq_rel" \
    "memory_order_acquire" \
    "Non-atomic race|Safety violation"
fi

if should_run_suite "pipeline_slot"; then
  run_safety "pipeline_slot" "pipeline_slot_harness.c"
  run_buggy "pipeline_slot" "buggy-ack-relaxed" "pipeline_slot_harness.c" \
    "phaslit_atomic_pipeline_slot_acknowledge" \
    "memory_order_release" \
    "memory_order_relaxed" \
    "Attempt to access freed memory|Non-atomic race"
  run_buggy "pipeline_slot" "buggy-ack-load-relaxed" "pipeline_slot_harness.c" \
    "phaslit_atomic_pipeline_slot_acknowledged_generation" \
    "memory_order_acquire" \
    "memory_order_relaxed" \
    "Attempt to access freed memory|Non-atomic race"
  run_buggy "pipeline_slot" "buggy-publish-relaxed" "pipeline_slot_harness.c" \
    "phaslit_atomic_pipeline_slot_publish" \
    "atomic_store_explicit(&slot->sequence, seq + 2ULL, memory_order_release);" \
    "atomic_store_explicit(&slot->sequence, seq + 2ULL, memory_order_relaxed);" \
    "Non-atomic race|Attempt to read from uninitialized memory|Safety violation"
fi

if should_run_suite "generation_and_active"; then
  run_safety "generation_and_active" "generation_and_active_harness.c"
  run_buggy "generation_and_active" "buggy-generation-increment-relaxed" "generation_and_active_harness.c" \
    "phaslit_atomic_generation_increment" \
    "memory_order_release" \
    "memory_order_relaxed" \
    "Non-atomic race|Safety violation"
  run_buggy "generation_and_active" "buggy-active-load-relaxed" "generation_and_active_harness.c" \
    "phaslit_triple_buffer_is_active" \
    "memory_order_acquire" \
    "memory_order_relaxed" \
    "Non-atomic race|Safety violation"
fi

if [[ "${MATCHED_SUITES}" -eq 0 ]]; then
  echo "Error: No GenMC suite matched --suite='${SUITE_FILTER}'." >&2
  exit 1
fi

if [[ "${COMPILE_CHECK}" -eq 1 ]]; then
  echo "OK: GenMC compile-check passed (suites: ${MATCHED_SUITES}, variants: ${TOTAL_VARIANTS})"
else
  echo "OK: GenMC verification passed (suites: ${MATCHED_SUITES}, runs: ${TOTAL_RUNS}, models: ${MODELS[*]})"
fi
