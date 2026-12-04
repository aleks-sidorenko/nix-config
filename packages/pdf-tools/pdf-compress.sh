usage() {
  cat <<USAGE
Usage: pdf-compress [--dpi N] FILE.pdf [FILE.pdf...]

Shrink each PDF by downsampling its images to N dpi (default 144, still
legible for scanned text), writing FILE.compressed.pdf beside it. Lossy, so
the original is kept. A result no smaller than the original is discarded.
USAGE
}

dpi=144
files=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dpi)
      [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || die "--dpi needs a positive number"
      dpi="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) die "unknown option: $1" ;;
    *)
      files+=("$1")
      shift
      ;;
  esac
done
if [[ ${#files[@]} -eq 0 ]]; then
  usage >&2
  exit 1
fi

size() {
  numfmt --to=iec "$1"
}

compress() {
  local input="$1" output="${1%.*}.compressed.pdf" tmp before after
  [[ -f "$input" ]] || {
    warn "not a file: $input"
    return 1
  }
  [[ ! -e "$output" ]] || {
    warn "already exists: $output"
    return 1
  }

  # A failed run must not leave a half-written PDF under the final name.
  tmp=$(mktemp "$output.XXXXXX")
  # Level 1.3 comes out larger and can corrupt pages; mono images only
  # downsample by subsampling.
  if ! gs -q -dNOPAUSE -dBATCH -dSAFER \
    -sDEVICE=pdfwrite \
    -dCompatibilityLevel=1.4 \
    -dPDFSETTINGS=/screen \
    -dEmbedAllFonts=true -dSubsetFonts=true \
    -dColorImageDownsampleType=/Bicubic -dColorImageResolution="$dpi" \
    -dGrayImageDownsampleType=/Bicubic -dGrayImageResolution="$dpi" \
    -dMonoImageDownsampleType=/Subsample -dMonoImageResolution="$dpi" \
    -sOutputFile="$tmp" "$input"; then
    rm -f "$tmp"
    warn "ghostscript failed: $input"
    return 1
  fi

  before=$(stat -c %s "$input")
  after=$(stat -c %s "$tmp")
  if [[ "$after" -ge "$before" ]]; then
    rm -f "$tmp"
    warn "not smaller ($(size "$after") vs $(size "$before")), skipped: $input"
    return 0
  fi
  chmod --reference="$input" "$tmp"
  mv "$tmp" "$output"
  log "$input: $(size "$before") -> $(size "$after") ($output)"
}

rc=0
for file in "${files[@]}"; do
  compress "$file" || rc=1
done
exit "$rc"
