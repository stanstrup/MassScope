# Compose the global filter state into Spectra/xcms filter calls.
#
# Two entry points so single-file views (spectrum, MS map) get the SAME filters
# as the multi-file chromatogram views:
#   apply_filters         -> MsExperiment (TIC/BPC/EIC via chromatogram)
#   apply_filters_spectra -> Spectra      (spectrum, peak map)

# Per-dimension filter arguments: each returns what its filter call takes, or
# NULL when the filter leaves that dimension open. Both appliers below use them,
# so the MsExperiment and Spectra paths can't drift apart (the equivalence the
# filter tests check).
.fin <- function(v) length(v) == 1 && isTRUE(is.finite(v))
.flt_level <- function(f) if (.fin(f$ms_level)) as.integer(f$ms_level)
.flt_rt <- function(f) if (.fin(f$rt_min) || .fin(f$rt_max))
  c(if (.fin(f$rt_min)) f$rt_min else -Inf, if (.fin(f$rt_max)) f$rt_max else Inf)
.flt_mz <- function(f) if (.fin(f$mz_min) || .fin(f$mz_max))
  c(if (.fin(f$mz_min)) f$mz_min else 0, if (.fin(f$mz_max)) f$mz_max else Inf)
.flt_pol <- function(f) if (!is.null(f$polarity) && !identical(f$polarity, "any"))
  if (identical(f$polarity, "pos")) 1L else 0L
.flt_int <- function(f) {
  has_min <- !is.null(f$int_min) && is.finite(f$int_min) && f$int_min > 0
  has_max <- !is.null(f$int_max) && is.finite(f$int_max)
  if (!has_min && !has_max) return(NULL)
  c(if (has_min) f$int_min else 0, if (has_max) f$int_max else Inf)
}
# m/z exclusion ("EIC in reverse"): the args Spectra::filterMzValues(keep = FALSE)
# takes. One shared tolerance, because filterMzValues accepts only a length-1
# tolerance/ppm. Unit "ppm" -> tolerance 0, ppm = tol; "Da" -> the reverse.
.flt_mzx <- function(f) {
  mz <- f$mz_exclude; mz <- mz[is.finite(mz)]
  tol <- f$mz_exclude_tol
  if (!length(mz) || !.fin(tol) || tol <= 0) return(NULL)
  da <- identical(f$mz_exclude_unit, "Da")
  list(mz = sort(unique(mz)), tolerance = if (da) tol else 0, ppm = if (da) 0 else tol)
}
#' Logical mask: which of `mz` lie inside any exclusion window of `x`
#' (.flt_mzx() output). Window = mz +/- (tolerance + ppm * mz / 1e6), the same
#' half-window Spectra uses. Pure, for values that are not peaks (precursor m/z).
#' @noRd
mz_excluded <- function(mz, x) {
  if (is.null(x) || !length(mz)) return(rep(FALSE, length(mz)))
  win <- x$tolerance + x$ppm * x$mz / 1e6
  vapply(mz, function(m) is.finite(m) && any(abs(m - x$mz) <= win), logical(1))
}

#' The global filter as a default list — the single source of truth for its
#' shape. Used by make_rv() (initial state) and as the base make_filter() fills.
#' ms_level defaults to 1 (MS1) at startup; everything else is unconstrained.
#' Peak-picking is NOT here — it is data processing, owned per view (Spectrum,
#' MS map) as a `centroid_spec()`, not a global filter of which spectra to select.
#' @noRd
empty_filter <- function() {
  list(rt_min = NA_real_, rt_max = NA_real_,
       mz_min = NA_real_, mz_max = NA_real_,
       ms_level = 1L, polarity = "any",
       int_min = NA_real_, int_max = NA_real_,
       mz_exclude = numeric(0), mz_exclude_tol = 10, mz_exclude_unit = "ppm",
       spectrum_id_rules = list())
}

#' Build a filter list from the mod_filter UI inputs. rt inputs are in `unit`
#' (display) and stored in seconds; blank/non-finite numerics become NA (no
#' constraint); ms_level "all" -> NA, unset -> the default. Keeps the input->filter coercion in
#' one place so adding a field touches the schema and the appliers only.
#' @noRd
make_filter <- function(inputs, unit) {
  num <- function(v) if (is.null(v) || !is.finite(v)) NA_real_ else v
  f <- empty_filter()
  f$rt_min  <- rt_to_sec(num(inputs$rt_min), unit)
  f$rt_max  <- rt_to_sec(num(inputs$rt_max), unit)
  f$mz_min  <- num(inputs$mz_min);  f$mz_max  <- num(inputs$mz_max)
  f$int_min <- num(inputs$int_min); f$int_max <- num(inputs$int_max)
  # NULL = the Filters panel has not rendered yet: keep the default level (MS1).
  # Only an explicit "all" lifts the constraint; reading NULL as "all" leaked
  # MSn scans into the single-file views until the panel was first opened.
  f$ms_level <- if (is.null(inputs$ms_level)) f$ms_level
                else if (identical(inputs$ms_level, "all")) NA_integer_
                else as.integer(inputs$ms_level)
  f$polarity <- if (!is.null(inputs$polarity)) inputs$polarity else "any"
  f$spectrum_id_rules <- inputs$spectrum_id_rules %||% list()
  # NULL = the input has not bound yet: keep the defaults.
  if (!is.null(inputs$mz_exclude))
    f$mz_exclude <- sort(unique(parse_mz_list(inputs$mz_exclude)))
  if (!is.null(inputs$mz_exclude_tol)) f$mz_exclude_tol <- num(inputs$mz_exclude_tol)
  if (!is.null(inputs$mz_exclude_unit)) f$mz_exclude_unit <- inputs$mz_exclude_unit
  f
}

#' Parse a pasted list of m/z values (comma, semicolon or whitespace separated);
#' non-numbers are dropped. Shared by the EIC paste box and the m/z exclude list.
#' @noRd
parse_mz_list <- function(txt) {
  if (is.null(txt) || !nzchar(txt)) return(numeric(0))
  v <- suppressWarnings(as.numeric(strsplit(trimws(txt), "[,;[:space:]]+")[[1]]))
  v[is.finite(v)]
}

#' Effective MS level for chromatogram extraction (TIC/BPC/EIC): the filter's
#' ms_level when set, else 1 — chromatograms default to MS1. Keeps that default
#' in one place instead of inline in each chromatogram view.
#' @noRd
chrom_ms_level <- function(f) {
  if (!is.null(f$ms_level) && is.finite(f$ms_level)) as.integer(f$ms_level) else 1L
}

# --- profile mode / peak picking ---------------------------------------------
# Profile spectra carry every detector sample, so one Orbitrap MS1 scan is ~17k
# points where its centroid list is ~1k. Left raw, the spectrum view draws a
# stick per sample and the MS map reads ~29M points (460 MB) per file. The fix is
# Spectra::pickPeaks() — a LAZY processing step, applied when peaks are read, so
# nothing is materialised until a view actually asks for the data.
#
# Peak picking is DATA PROCESSING, not filtering, so it is not part of the global
# filter. Each view that draws peaks (Spectrum, MS map) owns a `centroid_spec()`
# from its own panel and passes it to the extraction functions.

#' Centroiding parameters for one view — a small spec passed alongside the filter
#' to the extraction functions (never part of the filter itself). `mode` is the
#' policy; `snr` / `hws` / `k` are the exposed Spectra::pickPeaks() knobs.
#'   mode "off"  — no peak picking (draw the raw profile trace)
#'        "auto" — pick only the MS levels detected as profile (mixed-file safe)
#'        "on"   — pick every MS level present (force, even if flagged centroid)
#'   snr — signal-to-noise threshold (0 = keep every local maximum)
#'   hws — half-window size in points for local-maximum detection
#'   k   — m/z refinement: recompute each centroid's m/z as the intensity-weighted
#'         mean of the +/- k neighbouring raw points (0 = use the apex as-is)
#' @noRd
centroid_spec <- function(mode = "off", snr = 0, hws = 2L, k = 0L) {
  int <- function(v, lo, d) { v <- suppressWarnings(as.integer(v))
    if (length(v) != 1 || is.na(v) || v < lo) d else v }
  num <- function(v, lo, d) { v <- suppressWarnings(as.numeric(v))
    if (length(v) != 1 || is.na(v) || v < lo) d else v }
  list(mode = if (mode %in% c("off", "auto", "on")) mode else "off",
       snr = num(snr, 0, 0), hws = int(hws, 1L, 2L), k = int(k, 0L, 0L))
}

#' Which MS levels of `sp` hold PROFILE spectra (integer(0) = none).
#'
#' Resolved per MS LEVEL, not per file, because mixed files are common: a Thermo
#' DDA run is routinely profile MS1 + centroided MS2. Peak-picking such a file
#' wholesale would run pickPeaks over the already-centroided MS2 spectra, and
#' local-maximum detection on a centroid list DISCARDS every peak whose
#' neighbour is more intense — it would quietly gut the MS2 spectra. So we hand
#' the profile levels to pickPeaks(msLevel.=) and it leaves the rest alone.
#'
#' Source of truth is the file's own `centroided` flag (mzML records it per
#' spectrum; mzR and Spectra both surface it). When nothing is declared (CDF,
#' some writers) fall back to Spectra's peak-shape heuristic on a spread of
#' spectra, and treat the file as all-profile or all-centroid on that verdict.
#' Undecidable means centroided — never peak-pick on a guess.
#' @noRd
profile_ms_levels <- function(sp) {
  if (!length(sp)) return(integer(0))
  lev <- Spectra::msLevel(sp)
  cen <- tryCatch(Spectra::centroided(sp),
                  error = function(e) rep(NA, length(sp)))
  if (any(!is.na(cen)))
    return(sort(unique(lev[!is.na(cen) & !cen])))
  idx <- unique(round(seq(1, length(sp), length.out = min(5L, length(sp)))))
  h <- tryCatch(Spectra::isCentroided(sp[idx]), error = function(e) NA)
  h <- h[!is.na(h)]
  if (!length(h) || all(h)) return(integer(0))
  sort(unique(lev))
}

#' Are any of these spectra profile-mode? (Used by the spectrum view to decide
#' between a continuous trace and m/z sticks.)
#' @noRd
is_profile_spectra <- function(sp) length(profile_ms_levels(sp)) > 0

#' The MS levels to peak-pick under a centroid_spec()'s mode (integer(0) = none).
#' @noRd
centroid_ms_levels <- function(sp, cp) {
  mode <- cp$mode %||% "off"
  if (identical(mode, "off") || !length(sp)) return(integer(0))
  if (identical(mode, "on")) return(sort(unique(Spectra::msLevel(sp))))
  profile_ms_levels(sp)
}

#' Apply the global filter `f` to an MsExperiment (TIC/BPC/EIC).
#'
#' Deliberately does NOT centroid, even on profile data: a chromatogram sums (or
#' maxes) intensities across an m/z window, which is correct on profile samples
#' and matches the TIC the instrument wrote. Peak-picking first would change the
#' reported intensities for no benefit. Centroiding is a spectrum-level concern —
#' see apply_filters_spectra().
#' @noRd
apply_filters <- function(x, f) {
  if (!is.null(v <- .flt_level(f))) x <- xcms::filterMsLevel(x, v)
  if (!is.null(v <- .flt_rt(f)))    x <- xcms::filterRt(x, rt = v)
  if (!is.null(v <- .flt_mz(f)))    x <- Spectra::filterMzRange(x, mz = v)
  if (!is.null(v <- .flt_mzx(f)))
    x <- MsExperiment::filterSpectra(x, Spectra::filterMzValues, mz = v$mz,
                                     tolerance = v$tolerance, ppm = v$ppm, keep = FALSE)
  if (!is.null(v <- .flt_pol(f)))
    x <- MsExperiment::filterSpectra(x, Spectra::filterPolarity, polarity = v)
  if (!is.null(v <- .flt_int(f)))
    x <- MsExperiment::filterSpectra(x, Spectra::filterIntensity, intensity = v)
  if (has_id_rules(f))
    x <- MsExperiment::filterSpectra(x, .filter_spectrumid, rules = f$spectrum_id_rules)
  x
}

#' Apply the global filter `f` to a Spectra object (spectrum view, MS map).
#'
#' Ordered in two stages. The SPECTRUM-level filters (ms level, rt, polarity,
#' spectrum id) run first — they only subset spectra, so they make everything
#' after them cheaper. Centroiding then runs on the raw profile trace, and only
#' then do the PEAK-level filters (m/z range, m/z exclusion, intensity) apply, to the centroids.
#' That order matters: an intensity floor applied to profile samples would clip
#' the flanks off every peak before pickPeaks saw its shape. The peak-level
#' filters commute with each other, so already-centroided files see no change.
#'
#' `Spectra::` qualification on pickPeaks is REQUIRED, not style: attaching xcms
#' pulls in an MSnbase `pickPeaks` generic that masks ProtGenerics', and an
#' unqualified call then fails to dispatch on a Spectra object.
#'
#' `cp` is a centroid_spec() (or NULL = no peak picking). It is passed separately
#' from `f` because peak picking is processing, not spectrum selection — with
#' `cp = NULL` this is a pure filter and matches apply_filters() (the equivalence
#' invariant the filter tests rest on).
#' @noRd
apply_filters_spectra <- function(sp, f, cp = NULL) {
  if (!is.null(v <- .flt_level(f))) sp <- Spectra::filterMsLevel(sp, v)
  if (!is.null(v <- .flt_rt(f)))    sp <- Spectra::filterRt(sp, rt = v)
  if (!is.null(v <- .flt_pol(f)))   sp <- Spectra::filterPolarity(sp, v)
  if (has_id_rules(f))
    sp <- .filter_spectrumid(sp, f$spectrum_id_rules)

  if (!is.null(cp)) {
    lv <- centroid_ms_levels(sp, cp)
    if (length(lv))
      sp <- Spectra::pickPeaks(sp, halfWindowSize = cp$hws, snr = cp$snr,
                               k = cp$k, msLevel. = lv)
  }

  if (!is.null(v <- .flt_mz(f)))  sp <- Spectra::filterMzRange(sp, mz = v)
  if (!is.null(v <- .flt_mzx(f)))
    sp <- Spectra::filterMzValues(sp, mz = v$mz, tolerance = v$tolerance,
                                  ppm = v$ppm, keep = FALSE)
  if (!is.null(v <- .flt_int(f))) sp <- Spectra::filterIntensity(sp, intensity = v)
  sp
}

# Does the filter carry any spectrum-ID rule with a non-empty term?
has_id_rules <- function(f) {
  rules <- f$spectrum_id_rules %||% list()
  any(vapply(rules, function(r) nzchar(r$text %||% ""), logical(1)))
}

# Keep spectra by their spectrumId against a list of rules (each
# list(mode = "contains"|"exclude", text = ...)), e.g. require "function=1" and
# exclude "process=0". Used for Waters-style function/scanEvent subsetting.
.filter_spectrumid <- function(sp, rules) {
  ids <- tryCatch(sp$spectrumId, error = function(e) NULL)
  if (is.null(ids)) return(sp)
  sp[match_spectrum_id_rules(ids, rules)]
}

#' Logical keep-mask for spectrum ids given a list of rules. Empty-term rules are
#' ignored; "contains" rules are ANDed (the id must contain the fixed term) and
#' "exclude" rules require the term to be absent. No effective rule keeps all.
#' Pure (no Spectra dependency) so it can be unit-tested directly.
#' @noRd
match_spectrum_id_rules <- function(ids, rules) {
  keep <- rep(TRUE, length(ids))
  for (rule in rules) {
    txt <- rule$text %||% ""
    if (!nzchar(txt)) next
    hit <- grepl(txt, ids, fixed = TRUE)
    keep <- keep & if (identical(rule$mode, "exclude")) !hit else hit
  }
  keep
}

#' Combined data ranges across the included files (for input hints).
#' @noRd
combined_ranges <- function(files_df) {
  rng <- function(lo, hi) {
    lo <- suppressWarnings(min(lo, na.rm = TRUE))
    hi <- suppressWarnings(max(hi, na.rm = TRUE))
    if (!is.finite(lo) || !is.finite(hi)) NULL else c(lo, hi)
  }
  split_vals <- function(x) {
    x <- as.character(x); x <- x[!is.na(x) & nzchar(x)]
    unique(unlist(strsplit(x, ",\\s*")))
  }
  list(
    rt = rng(files_df$rt_min, files_df$rt_max),
    mz = rng(files_df$mz_min, files_df$mz_max),
    # numeric order: as text "10" would sort before "2"
    ms_levels  = { v <- split_vals(files_df$ms_levels)
                   v[order(suppressWarnings(as.integer(v)))] },
    polarities = setdiff(split_vals(files_df$polarities), c("", NA)),
    charges    = sort(as.integer(split_vals(files_df$charges)))
  )
}
