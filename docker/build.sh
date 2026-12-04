#!/bin/bash
#
# Build script for Harmonie Docker image with OCI annotations.

set -euo pipefail

script_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd -- "${script_dir}/.." && pwd)"

repo_url="${REPO_URL:-https://github.com/mxschll/harmonie}"
base_image="${BASE_IMAGE:-docker.io/library/python}"
base_tag="${BASE_TAG:-3.12-slim}"
variant="${VARIANT:-cpu}"
variant="${variant,,}"
image_name="${IMAGE_NAME:-harmonie}"
image_name="${image_name,,}"
git_ref="${GIT_REF:-${VERSION:-}}"
git_ref_lower="${git_ref,,}"
full_base_image="${base_image}:${base_tag}"

case "${variant}" in
  cpu)
    tag_suffix=""
    ;;
  gpu)
    tag_suffix="-gpu"
    ;;
  *)
    printf 'Error: VARIANT must be "cpu" or "gpu" (got %q).\n' "${variant}" >&2
    exit 1
    ;;
esac

resolve_vcs_ref() {
  local target_ref="$1"
  local resolved=""

  if resolved="$(git -C "${repo_root}" rev-parse --verify --quiet "${target_ref}^{commit}" 2>/dev/null)"; then
    printf '%s\n' "${resolved}"
  elif resolved="$(git -C "${repo_root}" rev-parse --verify --quiet "origin/${target_ref}^{commit}" 2>/dev/null)"; then
    printf '%s\n' "${resolved}"
  else
    local remote_refs=""
    remote_refs="$(git ls-remote "${repo_url}.git" \
      "refs/tags/${target_ref}^{}" "refs/tags/${target_ref}" "refs/heads/${target_ref}" 2>/dev/null || true)"
    resolved="$(printf '%s\n' "${remote_refs}" | awk '
      $2 ~ /\^\{\}$/ { peeled=$1 }
      $2 ~ /^refs\/tags\// && $2 !~ /\^\{\}$/ { tag=$1 }
      $2 ~ /^refs\/heads\// { head=$1 }
      END {
        if (peeled != "") print peeled;
        else if (tag != "") print tag;
        else if (head != "") print head;
      }' || true)"
    printf '%s\n' "${resolved:-unknown}"
  fi
}

# Resolve latest v* tag via git (remote first when building 'latest', local first otherwise)
if [[ "${git_ref_lower}" == "latest" ]]; then
  latest_tag="$(git ls-remote --tags --sort=-v:refname "${repo_url}.git" 'v*' 2>/dev/null \
    | awk -F'/' '!/\^\{\}$/ {print $NF; exit}' || true)"
  if [[ -z "${latest_tag}" ]]; then
    latest_tag="$(git -C "${repo_root}" tag -l 'v*' --sort=-v:refname | head -n 1 || true)"
  fi
else
  latest_tag="$(git -C "${repo_root}" tag -l 'v*' --sort=-v:refname | head -n 1 || true)"
  if [[ -z "${latest_tag}" ]]; then
    latest_tag="$(git ls-remote --tags --sort=-v:refname "${repo_url}.git" 'v*' 2>/dev/null \
      | awk -F'/' '!/\^\{\}$/ {print $NF; exit}' || true)"
  fi
fi

# Resolve build source mode, ref_name, version, and full 40-char vcs_ref
if [[ -z "${git_ref}" ]]; then
  docker_git_ref=""
  vcs_ref="$(git -C "${repo_root}" rev-parse HEAD 2>/dev/null || printf 'unknown')"
  exact_tag="$(git -C "${repo_root}" describe --tags --match 'v*' --exact-match 2>/dev/null || true)"
  if [[ -n "${exact_tag}" ]]; then
    ref_name="${exact_tag}"
    version="${exact_tag#v}"
  else
    ref_name="$(git -C "${repo_root}" rev-parse --abbrev-ref HEAD 2>/dev/null || printf 'local')"
    version="$(git -C "${repo_root}" describe --tags --match 'v*' --always 2>/dev/null || printf '%s' "${ref_name}")"
    version="${version#v}"
  fi
elif [[ "${git_ref_lower}" == "dev" || "${git_ref_lower}" == "devel" || "${git_ref_lower}" == "local" ]]; then
  docker_git_ref="dev"
  vcs_ref="$(git -C "${repo_root}" rev-parse HEAD 2>/dev/null || printf 'unknown')"
  ref_name="dev"
  version="$(git -C "${repo_root}" describe --tags --match 'v*' --always 2>/dev/null || printf 'dev')"
  version="${version#v}"
elif [[ "${git_ref_lower}" == "latest" ]]; then
  if [[ -z "${latest_tag}" ]]; then
    printf 'Error: could not resolve latest tag from %s\n' "${repo_url}" >&2
    exit 1
  fi
  docker_git_ref="${latest_tag}"
  ref_name="${latest_tag}"
  version="${latest_tag#v}"
  vcs_ref="$(resolve_vcs_ref "${latest_tag}")"
else
  if ! git -C "${repo_root}" rev-parse --verify --quiet "refs/tags/${git_ref}" >/dev/null \
     && ! git -C "${repo_root}" rev-parse --verify --quiet "refs/heads/${git_ref}" >/dev/null; then
    if git -C "${repo_root}" rev-parse --verify --quiet "refs/tags/v${git_ref}" >/dev/null; then
      git_ref="v${git_ref}"
    elif [[ -n "$(git ls-remote --tags "${repo_url}.git" "refs/tags/v${git_ref}" 2>/dev/null || true)" ]]; then
      git_ref="v${git_ref}"
    fi
  fi

  docker_git_ref="${git_ref}"
  ref_name="${git_ref}"
  version="${git_ref#v}"
  vcs_ref="$(resolve_vcs_ref "${git_ref}")"
fi

is_latest_tag="false"
if [[ -n "${latest_tag}" && "${ref_name#v}" == "${latest_tag#v}" ]]; then
  is_latest_tag="true"
fi

# Compute image tags following the repository tagging scheme
tags=()
if [[ "${ref_name}" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  patch="${BASH_REMATCH[3]}"
  tags+=(
    "${image_name}:${major}.${minor}.${patch}${tag_suffix}"
    "${image_name}:${major}.${minor}${tag_suffix}"
    "${image_name}:${major}${tag_suffix}"
  )
  if [[ "${is_latest_tag}" == "true" ]]; then
    tags+=("${image_name}:latest${tag_suffix}")
  fi
elif [[ "${ref_name}" =~ ^v?([0-9]+)\.([0-9]+)\.([0-9]+)-([0-9A-Za-z.-]+)$ ]]; then
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  patch="${BASH_REMATCH[3]}"
  prerelease="${BASH_REMATCH[4]}"
  tags+=("${image_name}:${major}.${minor}.${patch}-${prerelease}${tag_suffix}")
elif [[ "${ref_name}" == "dev" || "${ref_name}" == "main" ]]; then
  tags+=("${image_name}:dev${tag_suffix}")
else
  tags+=("${image_name}:${ref_name//\//-}${tag_suffix}")
fi

printf -v build_date '%(%Y-%m-%dT%H:%M:%S%z)T'
docker image pull "${full_base_image}" >/dev/null 2>&1 || true
base_digest="$(docker inspect --format='{{index .RepoDigests 0}}' "${full_base_image}" 2>/dev/null | cut -d'@' -f2 | tr -cd '[:alnum:]:' || true)"

printf '<<<<<<<<< BUILD ARGUMENTS >>>>>>>>>\n'
printf 'Variant:\t\t%s\n' "${variant}"
printf 'Base Image:\t\t%s\n' "${full_base_image}"
printf 'Base Image Digest:\t%s\n' "${base_digest:-unknown}"
printf 'Build Timestamp:\t%s\n' "${build_date}"
printf 'Harmonie Ref:\t\t%s\n' "${ref_name}"
printf 'Harmonie Version:\t%s\n' "${version}"
printf 'Harmonie Revision:\t%s\n' "${vcs_ref}"
printf 'Git Ref (arg):\t\t%s\n' "${docker_git_ref:-<local>}"
printf 'Image Tags:\t\t%s\n' "${tags[*]}"

tag_args=()
for tag in "${tags[@]}"; do
  tag_args+=(--tag "${tag}")
done

docker build \
  "$@" \
  -f "${repo_root}/Dockerfile" \
  --build-arg BASE_IMAGE="${base_image}" \
  --build-arg BASE_TAG="${base_tag}" \
  --build-arg VARIANT="${variant}" \
  --build-arg BASE_IMAGE_DIGEST="${base_digest}" \
  --build-arg BUILD_DATE="${build_date}" \
  --build-arg GIT_REF="${docker_git_ref}" \
  --build-arg IMAGE_NAME="${image_name}" \
  --build-arg REPO_URL="${repo_url}" \
  --build-arg VCS_REF="${vcs_ref}" \
  --build-arg VERSION="${version}" \
  "${tag_args[@]}" \
  "${repo_root}"
