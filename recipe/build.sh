#!/bin/bash
set -euxo pipefail

# Skip mongo's tools/bazel wrapper guard so stock bazel works as $BAZEL_REAL.
export BAZELISK_SKIP_WRAPPER=1

# conda exports GCC/LD/NM/STRIP as bare names, and gen-bazel-toolchain copies
# them into tool_path(), where Bazel resolves relative paths against
# //bazel_toolchain and they do not exist. It already absolutizes CC.
# TODO: fix upstream in conda-forge/bazel-toolchain; workaround here until then.
for _tool in GCC LD NM STRIP; do
  _resolved="$(command -v "${!_tool:-}" 2>/dev/null || true)"
  if [ -n "${_resolved}" ]; then
    export "${_tool}=${_resolved}"
  fi
done
unset _tool _resolved

# Mongo's vendored third-party configs assume its own ISA baseline: snappy
# hard-enables SSE4.2 on linux-64 and NEON-CRC32 on linux-aarch64. These go in
# CFLAGS/CXXFLAGS, not --copt, because gen-bazel-toolchain strips -march/-mcpu/
# -mtune when deriving the build (exec) toolchain, keeping them off the arm64
# exec compiler when osx-64 cross-builds. macOS x86_64 needs nothing.
case "${target_platform}" in
  linux-64)       _isa="-march=sandybridge -mtune=generic -mprefer-vector-width=128" ;;
  linux-aarch64)  _isa="-march=armv8.2-a -mtune=generic" ;;
  *)              _isa="" ;;
esac
if [ -n "${_isa}" ]; then
  export CFLAGS="${CFLAGS} ${_isa}"
  export CXXFLAGS="${CXXFLAGS} ${_isa}"
fi
unset _isa

# Generates the //bazel_toolchain package (conda compilers as a cc toolchain).
gen-bazel-toolchain

# The WASM JS engine is built through wasi_transition, which replaces
# --extra_toolchains with the WASI toolchain. Tools built from inside that
# configuration (wit-bindgen and its crates) inherit the replaced list, so the
# conda toolchains passed below never reach them. On Linux nothing else can
# take their place: .bazelrc sets BAZEL_DO_NOT_DETECT_CPP_TOOLCHAIN=1 and
# MongoDB's own toolchain only matches the distributions it knows. Registered
# toolchains are not touched by the transition, so register them as well.
if [[ "$(uname -s)" == Linux ]]; then
  cat >> MODULE.bazel <<'EOF'

register_toolchains(
    "//bazel_toolchain:cc_cf_toolchain",
    "//bazel_toolchain:cc_cf_host_toolchain",
)
EOF
fi

# 8.3+ generates per-package .auto_header/ Bazel packages at build time. Only
# mongo's bazelisk wrapper runs the generator, and its output is gitignored, so
# the tarball has none. RG_PATH/FORCE_NO_FD keep it off MongoDB's S3 bucket.
export RG_PATH=rg
export FORCE_NO_FD=1
python -c "
import sys; sys.path.insert(0, '.')
from pathlib import Path
from bazel.auto_header.auto_header import gen_auto_headers
from bazel.auto_header.gen_all_headers import spawn_all_headers_thread
root = Path.cwd()
t, s = spawn_all_headers_thread(root)
a = gen_auto_headers(root)
t.join()
if not (a['ok'] and s['ok']):
    sys.exit('auto_header generation failed: %r %r' % (a['err'], s['err']))
"

# The upstream wrapper generates the selectors that resmoke.bzl loads during analysis.
python -X utf8 bazel/resmoke/derive_suite_selectors.py

DEFINES=(
  # Mongo derives MONGO_VERSION from `git describe`; empty in tarball builds.
  --define=MONGO_VERSION="${PKG_VERSION}"
)

WRAPPER_INDEPENDENCE=(
  # .bazelrc defaults --build_enterprise=True; mongo's wrapper injects =False
  # but the injection is unreliable through stock bazel.
  --build_enterprise=False
  # The wrapper sets this when src/mongo/db/modules/atlas is absent, as here.
  # Inert while build_enterprise=False; kept for parity with upstream.
  --//bazel/config:build_atlas=False
  # Global select() with no_match_error in MONGO_LINUX_CC_COPTS, also applied
  # on macOS via MONGO_GLOBAL_COPTS.
  --//bazel/config:running_through_bazelisk=true
)

# Vendored asio falls through to std::result_of (removed in libc++ C++20);
# ASIO_HAS_STD_INVOKE_RESULT switches to std::invoke_result. Asio's own
# auto-detect for this only fires for MSVC. Must be global to avoid ODR
# violation across translation units that include asio headers.
THIRD_PARTY_CXX_COMPAT=(
  --copt=-DASIO_HAS_STD_INVOKE_RESULT=1
)

# gcc 14 promoted these C diagnostics from warning to default-error, which
# --disable_warnings_as_errors does not catch. Hit by vendored C deps
# (libbson, kms-message, wiredtiger, zlib, zstd, pcre2, timelib).
THIRD_PARTY_C_COMPAT=(
  --conlyopt=-Wno-error=implicit-function-declaration
  --conlyopt=-Wno-error=implicit-int
  --conlyopt=-Wno-error=int-conversion
  --conlyopt=-Wno-error=incompatible-pointer-types
)

COMMON_BAZEL_ARGS=(
  --config=local
  --crosstool_top=//bazel_toolchain:toolchain
  --disable_warnings_as_errors=True
  --extra_toolchains=//bazel_toolchain:cc_cf_toolchain
  --extra_toolchains=//bazel_toolchain:cc_cf_host_toolchain
  --verbose_failures
  # Bazel passes external repo roots as -iquote, which angle-bracket includes
  # never search. Mongo's own toolchain emits -isystem for them via its
  # external_include_paths feature; bazel-toolchain has none. Needed for
  # <absl/hash/hash.h> in src/mongo/base/string_data.h and <src/core/...> in
  # src/mongo/transport/grpc. "~" is Bazel 7 external repo naming.
  # TODO: add that feature upstream in conda-forge/bazel-toolchain.
  --copt=-isystem
  --copt=external/abseil-cpp~
  --copt=-isystem
  --copt=external/grpc~
)

case "$(uname -s)" in
Linux)
  PLATFORM_TOOLCHAIN_FLAGS=(
    --cxxopt=-std=c++20
    # Mongo overrides sized operator delete; -fsized-deallocation enables the
    # C++14 sized variant so mongo's overrides are reached.
    --cxxopt=-fsized-deallocation
    --conlyopt=-std=c11
    # libbson's bson-config.h hard-asserts BSON_HAVE_STRNLEN=1; strnlen is
    # gated on _GNU_SOURCE in glibc <string.h> and not visible under
    # __STRICT_ANSI__ from -std=c11.
    --conlyopt=-D_GNU_SOURCE
    # Mongo's source is not strict-aliasing-safe.
    --copt=-fno-strict-aliasing
    # tcmalloc records frame pointers for allocation-site sampling.
    --copt=-fno-omit-frame-pointer
    # Mongo's code expects exact float arithmetic; no fused multiply-add.
    --copt=-ffp-contract=off
    # std::thread on glibc requires explicit pthread linkage.
    --copt=-pthread
    --linkopt=-pthread
    # Mongo's native toolchain links libm/libresolv/libatomic by default
    # (global_libs feature) but bazel-toolchain does not.
    --linkopt=-lm
    # Mongo uses res_* functions for DNS resolution.
    --linkopt=-lresolv
    # Mongo uses 128-bit atomics; gcc requires explicit libatomic linkage.
    --linkopt=-latomic
    # Export dynamic symbols for mongo's backtrace symbol resolution.
    --linkopt=-rdynamic
    # The embedded WASM object lacks a .note.GNU-stack section.
    --linkopt=-Wl,-z,noexecstack
  )
  PLATFORM_BAZEL_ARGS=(
    # Mongo source-level select() flag controlling compiler-specific paths.
    --compiler_type=gcc
  )
  if [[ "${build_platform}" == linux-aarch64 ]]; then
    # Rust links libc before the native archives used by wizer_driver.
    # Rescan it after zstd so the loader provides __stack_chk_guard.
    PLATFORM_BAZEL_ARGS+=(
      --@rules_rust//rust/settings:extra_exec_rustc_flag=-Clink-arg=-lc
    )
  fi
  ;;

Darwin)
  PLATFORM_TOOLCHAIN_FLAGS=(
    --cxxopt=-std=c++20
    --cxxopt=-fsized-deallocation
    --conlyopt=-std=c11
    --copt=-fno-strict-aliasing
    --copt=-fno-omit-frame-pointer
    --copt=-ffp-contract=off
    # libc++ advertises __cpp_lib_hardware_interference_size but does not
    # implement the constants. Mongo's fallback in stdx/new.h uses
    # alignof(std::max_align_t)=8 on arm64-darwin, under-sizing
    # CacheCombinedExclusive and failing the static_assert at aligned.h:65
    # for the 16-byte NetworkCounter::Together.
    --cxxopt=-DMONGO_CONFIG_MAX_EXTENDED_ALIGNMENT=64
    # Mongo links libraries as shared objects with symbols resolved later; its
    # Linux toolchain passes -Wl,--allow-shlib-undefined for this and ld64 has
    # no equivalent. Third-party .so links (tomcrypt) run in the exec
    # configuration, which --linkopt does not reach.
    --linkopt=-Wl,-undefined,dynamic_lookup
    --host_linkopt=-Wl,-undefined,dynamic_lookup
    # Restore the system libraries linked by MongoDB's Apple toolchain.
    --linkopt=-Wl,-framework,CoreFoundation
    --linkopt=-Wl,-framework,Security
    --linkopt=-lresolv
  )
  PLATFORM_BAZEL_ARGS=(
    # Override .bazelrc :macos default of -c dbg.
    -c opt
    # Bazel's XcodeLocalEnvProvider reads DEVELOPER_DIR from action env;
    # xcode-select sets the system default but does not export the var.
    --action_env=DEVELOPER_DIR="${DEVELOPER_DIR:-$(xcode-select -p)}"
    --action_env=MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-11.0}"
  )
  if [[ "${build_platform}" == osx-arm64 && "${target_platform}" == osx-64 ]]; then
    # MongoDB's .bazelrc otherwise targets the ARM build machine.
    PLATFORM_BAZEL_ARGS+=(
      --platforms=//bazel_toolchain:target_platform
      --cpu=darwin_x86_64
    )
  fi
  ;;

*)
  echo "Unsupported platform: $(uname -s)" >&2
  exit 1
  ;;
esac

BAZEL_ARGS=(
  "${COMMON_BAZEL_ARGS[@]}"
  "${PLATFORM_BAZEL_ARGS[@]}"
  "${WRAPPER_INDEPENDENCE[@]}"
  "${PLATFORM_TOOLCHAIN_FLAGS[@]}"
  "${THIRD_PARTY_C_COMPAT[@]}"
  "${THIRD_PARTY_CXX_COMPAT[@]}"
  "${DEFINES[@]}"
)

# conda-forge's Bazel 7.5 checks that its preinstalled files are dated
# more than nine years ahead. Refresh only a private copy. Keep the same
# directory depth so the relocated helpers can still find $BUILD_PREFIX/lib.
bazel_root=$(mktemp -d "${BUILD_PREFIX}/share/mongo-bazel.XXXXXX")
ls -l "${BUILD_PREFIX}"/share/bazel/install/*/A-server.jar
cp -R "${BUILD_PREFIX}/share/bazel/install" "${bazel_root}/install"
find "${bazel_root}/install" -type f -exec touch -mt "$(( $(date +%Y) + 10 ))10101010" {} +

# install-core builds mongod + mongos (per upstream docs/building.md).
bazel --output_user_root="${bazel_root}" build "${BAZEL_ARGS[@]}" install-core

mkdir -p "${PREFIX}/bin"
cp -v bazel-bin/install/bin/mongod "${PREFIX}/bin/mongod"
cp -v bazel-bin/install/bin/mongos "${PREFIX}/bin/mongos"
chmod +x "${PREFIX}/bin/mongod" "${PREFIX}/bin/mongos"

# Check the final ELF headers even when package tests are skipped.
if [[ "${target_platform}" == linux-* ]]; then
  for _bin in mongod mongos; do
    if ! "${READELF:-readelf}" -W -l "${PREFIX}/bin/${_bin}" |
        awk '$1 == "GNU_STACK" { ok = ($7 == "RW") } END { exit !ok }'; then
      echo "ERROR: expected a non-executable GNU_STACK in ${_bin}" >&2
      exit 1
    fi
  done
  unset _bin
fi

# Cross builds skip package tests. Verify the requested Mach-O slice before packaging.
if [ "$(uname -s)" = "Darwin" ]; then
  case "${target_platform}" in
    osx-64)    _expected_arch=x86_64 ;;
    osx-arm64) _expected_arch=arm64 ;;
    *) echo "Unsupported macOS target: ${target_platform}" >&2; exit 1 ;;
  esac
  for _bin in mongod mongos; do
    if ! "${LIPO:-lipo}" "${PREFIX}/bin/${_bin}" -verify_arch "${_expected_arch}"; then
      echo "ERROR: could not verify ${_expected_arch} in ${_bin} for ${target_platform}" >&2
      file "${PREFIX}/bin/${_bin}" >&2
      exit 1
    fi
    # Read all of nm's output so an early match cannot cause SIGPIPE under pipefail.
    if ! nm -arch "${_expected_arch}" -m -u "${PREFIX}/bin/${_bin}" |
        awk '/\(dynamically looked up\)/ { print; bad = 1 } END { exit bad + 0 }' >&2; then
      echo "ERROR: ${_bin} failed the dynamic_lookup symbol check" >&2
      exit 1
    fi
  done
  unset _expected_arch _bin
fi

# The Intel macOS job skips run_test.py. Check the precompiled JS engine
# inside both binaries before deleting Bazel's outputs.
if [[ "${target_platform}" == osx-64 && "${build_platform}" == osx-arm64 ]]; then
  python - "${PREFIX}/bin" <<'PYTHON'
import mmap
import sys
from pathlib import Path

guest = Path("bazel-bin/src/mongo/scripting/mozjs/wasm/mozjs_wasm_api.cwasm").read_bytes()
# Wasmtime 44 emits ELF even on macOS. Check ELF64, little-endian and EM_X86_64.
if not guest.startswith(b"\x7fELF\x02\x01") or int.from_bytes(guest[18:20], "little") != 62:
    sys.exit("Expected an x86_64 Wasmtime component for osx-64")
for name in ("mongod", "mongos"):
    with (Path(sys.argv[1]) / name).open("rb") as f, mmap.mmap(
        f.fileno(), 0, access=mmap.ACCESS_READ
    ) as binary:
        if binary.find(guest) < 0:
            sys.exit(f"{name} does not embed the expected SpiderMonkey WASM component")
PYTHON
fi

# Remove bazel's large symlinked output trees.
bazel --output_user_root="${bazel_root}" clean --expunge || true

