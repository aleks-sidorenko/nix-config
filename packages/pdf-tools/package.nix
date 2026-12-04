{
  lib,
  symlinkJoin,
  writeShellApplication,
  shell-lib,
  coreutils,
  findutils,
  gnugrep,
  ghostscript,
  img2pdf,
}:
let
  script =
    name: runtimeInputs: args:
    writeShellApplication (
      {
        inherit name;
        # GNU coreutils on macOS too, for numfmt, `stat -c` and `sort -z`.
        runtimeInputs = [ coreutils ] ++ runtimeInputs;
        text = ''
          # shellcheck source=/dev/null
          source ${shell-lib}
        ''
        + builtins.readFile ./${name}.sh;
      }
      // args
    );

  pdf-from-images = script "pdf-from-images" [
    findutils
    gnugrep
    img2pdf
  ] { };

  pdf-compress = script "pdf-compress" [ ghostscript ] {
    derivationArgs.postCheck = ''
      export PATH=${lib.makeBinPath [ ghostscript ]}:$PATH
      cd "$(mktemp -d)"
      mkdir scans
      # A photo-like gradient flate stores poorly, so downsampling shrinks it.
      for page in 1 2 10; do
        gs -q -dSAFER -dBATCH -dNOPAUSE -sDEVICE=png16m -r300 -g1200x1600 \
          -o "scans/$page.png" \
          -c "0 1 287 { dup 288 div $page 10 div 1 sethsbcolor 0 exch 2 mul 288 2 rectfill } for showpage"
      done

      ${lib.getExe pdf-from-images} scans
      pages=$(gs -q -dNODISPLAY -dNOSAFER -c "(scans.pdf) (r) file runpdfbegin pdfpagecount = quit")
      [ "$pages" = 3 ] || { echo "expected 3 pages, got $pages" >&2; exit 1; }
      if ${lib.getExe pdf-from-images} scans 2>/dev/null; then
        echo "pdf-from-images overwrote its output" >&2; exit 1
      fi

      "$target" --dpi 72 scans.pdf
      [ "$(stat -c %s scans.compressed.pdf)" -lt "$(stat -c %s scans.pdf)" ] \
        || { echo "pdf-compress did not shrink" >&2; exit 1; }
      out=$("$target" scans.pdf 2>&1) && { echo "pdf-compress overwrote its output" >&2; exit 1; }
      grep -q '^pdf-compress: already exists' <<<"$out" || { echo "got: $out" >&2; exit 1; }
    '';
  };
in
symlinkJoin {
  name = "pdf-tools";
  paths = [
    pdf-from-images
    pdf-compress
  ];
  meta.description = "Merge images into a PDF and shrink PDFs";
}
