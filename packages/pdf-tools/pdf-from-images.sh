usage() {
  cat <<USAGE
Usage: pdf-from-images [-o OUTPUT] [--page-size SIZE] [IMAGE|DIR...]

Merge images into one PDF, a page per image fitted to SIZE (default A4;
also A5, Letter, Legal, ...), without re-encoding them. A directory adds
its jpg, jpeg and png files in natural name order (2.jpg before 10.jpg);
files keep the order given. Defaults to the current directory. OUTPUT
defaults to <first argument's name>.pdf.
USAGE
}

output=""
page_size=A4
inputs=()
while [[ $# -gt 0 ]]; do
  case "$1" in
    --page-size)
      [[ $# -ge 2 ]] || die "$1 needs a size"
      page_size="$2"
      shift 2
      ;;
    -o | --output)
      [[ $# -ge 2 ]] || die "$1 needs a file name"
      output="$2"
      shift 2
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    -*) die "unknown option: $1" ;;
    *)
      inputs+=("$1")
      shift
      ;;
  esac
done
[[ ${#inputs[@]} -gt 0 ]] || inputs=(.)

images=()
for input in "${inputs[@]}"; do
  if [[ -d "$input" ]]; then
    while IFS= read -r -d '' image; do
      images+=("$image")
    done < <(find "$input" -maxdepth 1 -type f \
      \( -iname '*.jpg' -o -iname '*.jpeg' -o -iname '*.png' \) -print0 | sort -zV)
  elif [[ -f "$input" ]]; then
    images+=("$input")
  else
    die "no such file or directory: $input"
  fi
done
[[ ${#images[@]} -gt 0 ]] || die "no images in: ${inputs[*]}"

if [[ -z "$output" ]]; then
  name=$(basename "$(realpath "${inputs[0]}")")
  output="${name%.*}.pdf"
fi
[[ ! -e "$output" ]] || die "already exists: $output"

# Without a page size each page is the image at 72 dpi, so pdf-compress
# would find nothing above its target to downsample. Phone photos store
# their orientation in EXIF; a photo without one makes img2pdf complain.
img2pdf --pagesize "$page_size" --fit into --rotation=ifvalid \
  --output "$output" "${images[@]}" 2> >(grep -v '^Invalid rotation' >&2)
log "${#images[@]} images -> $output ($(numfmt --to=iec "$(stat -c %s "$output")"))"
