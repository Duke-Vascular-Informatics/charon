# =============================================================================
# atlas_api.R — shared ATLAS / WebAPI connection helpers for the label-prefixed
#                ATLAS scripts (check_dvi, fetch_dvi_members, push/update/rename)
# =============================================================================
#
# PURPOSE
# -------
# One place that decides WHICH ATLAS/WebAPI instance the phenotype_library
# scripts talk to, and HOW they authenticate. Before this file existed, each of
# check_dvi.R, fetch_dvi_members.R, push_dvi_concept_sets.R,
# update_dvi_concept_sets.R and rename_dvi_conceptset.R hard-coded the host and
# three of them carried identical copies of a curl wrapper. Centralising both
# makes a later move to WebAPI 3.x (ATLAS 3.0) a configuration change instead
# of a five-file edit. Lab-neutral: each lab's label prefix stays in the
# scripts themselves. Synced verbatim with charon via scripts/charon_manifest.txt.
#
# Sourced by those scripts; it is not meant to be run on its own.
#
# CONFIGURATION (environment variables, all optional)
# ---------------------------------------------------
#   ATLAS_BASE_URL  WebAPI root, e.g. https://atlas-demo.ohdsi.org/WebAPI.
#                   Defaults to ATLAS_DEFAULT_BASE_URL below (the public OHDSI
#                   demo); point it at the instance that holds your lab's
#                   label-prefixed objects.
#   ATLAS_API_KEY   A WebAPI 3.x personal API key (format wa_<id>_<secret>),
#                   sent as the X-API-KEY header. Not needed on WebAPI 2.x
#                   instances with security disabled (e.g. atlas-demo, 2.14). It is
#                   a secret: keep it in .env, never in code, never printed.
#
# WHY THE INSTANCE CHECK MATTERS
# ------------------------------
# ATLAS object IDs are local to one WebAPI database. A concept-set ID recorded
# against one instance means something unrelated (or nothing) on another server.
# dvi_index.yaml and every catalog.yaml external_alignment block record the
# `instance` their IDs came from; atlas_assert_instance() refuses to act on
# recorded IDs when ATLAS_BASE_URL points somewhere else. After a migration,
# re-run `check_dvi.R --refresh` against the new instance (which rewrites
# dvi_index.yaml with the new instance and IDs) before any by-ID operation.
#
# WEBAPI 3.x NOTES (checked 2026-12-08 against WebAPI v3.0.1 release notes and
# articles/APIKey_HOWTO.md)
#   * Security moved from Shiro to Spring Security with per-object permissions
#     and an "anonymous" system user; anonymous WRITES — which the guarded
#     writers rely on against a security-disabled 2.x instance — should not be assumed to work.
#   * Scripted clients authenticate with a personal API key in X-API-KEY.
# =============================================================================

# Default instance: the public OHDSI demo. Override with ATLAS_BASE_URL.
ATLAS_DEFAULT_BASE_URL <- "https://atlas-demo.ohdsi.org/WebAPI"

`%||%` <- function(x, y) if (is.null(x)) y else x

# -----------------------------------------------------------------------------
# atlas_base_url()
#   Returns the configured WebAPI root with any trailing slash removed.
#   Reads ATLAS_BASE_URL; falls back to ATLAS_DEFAULT_BASE_URL.
# -----------------------------------------------------------------------------
atlas_base_url <- function() {
  u <- Sys.getenv("ATLAS_BASE_URL", unset = "")
  if (!nzchar(u)) u <- ATLAS_DEFAULT_BASE_URL
  sub("/+$", "", u)
}

# -----------------------------------------------------------------------------
# atlas_api_key()
#   Returns the API key or "" when unset. Callers must never print the value.
# -----------------------------------------------------------------------------
atlas_api_key <- function() Sys.getenv("ATLAS_API_KEY", unset = "")

# -----------------------------------------------------------------------------
# atlas_same_instance(a, b)
#   TRUE when two WebAPI roots name the same instance (case- and
#   trailing-slash-insensitive). Used to compare a recorded `instance` field
#   against the configured one.
# -----------------------------------------------------------------------------
atlas_same_instance <- function(a, b) {
  norm <- function(x) tolower(sub("/+$", "", x %||% ""))
  identical(norm(a), norm(b))
}

# -----------------------------------------------------------------------------
# atlas_assert_instance(recorded, what)
#   Stops when IDs recorded against `recorded` would be used against a
#   different configured instance (see header). `what` names the source of the
#   IDs for the error message, e.g. "dvi_index.yaml".
# -----------------------------------------------------------------------------
atlas_assert_instance <- function(recorded, what) {
  if (is.null(recorded) || !nzchar(recorded)) return(invisible(TRUE))
  if (!atlas_same_instance(recorded, atlas_base_url())) {
    stop(sprintf(paste0(
      "%s records ATLAS IDs from %s, but ATLAS_BASE_URL is %s.\n",
      "IDs do not carry over between WebAPI instances. Run\n",
      "  Rscript phenotype_library/scripts/check_dvi.R --refresh\n",
      "against the new instance first, or unset ATLAS_BASE_URL."),
      what, recorded, atlas_base_url()), call. = FALSE)
  }
  invisible(TRUE)
}

# -----------------------------------------------------------------------------
# atlas_curl_json(method, url, body_file = NULL)
#   Shared curl wrapper used by the read and write scripts.
#   Returns list(code = <HTTP status string>, body = <response text>).
#   When ATLAS_API_KEY is set the X-API-KEY header is passed to curl through a
#   mode-0600 temp file (`-H @file`) so the key never appears on a command line
#   or in the process list. Requires curl >= 7.55 on PATH.
# -----------------------------------------------------------------------------
atlas_curl_json <- function(method, url, body_file = NULL) {
  resp <- tempfile(fileext = ".resp")
  on.exit(unlink(resp), add = TRUE)
  a <- c("-s", "-o", resp, "-w", "%{http_code}", "-X", method,
         "-H", "Content-Type: application/json", "-H", "Accept: application/json")
  key <- atlas_api_key()
  if (nzchar(key)) {
    hdr <- tempfile(fileext = ".hdr")
    file.create(hdr); Sys.chmod(hdr, "0600")
    writeLines(paste0("X-API-KEY: ", key), hdr)
    on.exit(unlink(hdr), add = TRUE)
    a <- c(a, "-H", paste0("@", hdr))
  }
  if (!is.null(body_file)) a <- c(a, "--data-binary", paste0("@", body_file))
  a <- c(a, url)
  # system() runs through a shell without quoting, so shQuote every argument or
  # any header containing a space is word-split.
  code <- paste(system(paste("curl", paste(shQuote(a), collapse = " ")), intern = TRUE),
                collapse = "")
  body <- if (file.exists(resp)) paste(readLines(resp, warn = FALSE), collapse = "\n") else ""
  list(code = code, body = body)
}

# -----------------------------------------------------------------------------
# atlas_get_json(url)
#   GET + parse JSON (simplifyVector = FALSE). Stops on a non-2xx status.
# -----------------------------------------------------------------------------
atlas_get_json <- function(url) {
  r <- atlas_curl_json("GET", url)
  if (!grepl("^2", r$code)) stop("Request failed for ", url, ": HTTP ", r$code, call. = FALSE)
  jsonlite::fromJSON(r$body, simplifyVector = FALSE)
}

# -----------------------------------------------------------------------------
# atlas_webapi_version()
#   Returns the instance's WebAPI version string from GET /info, or NA.
# -----------------------------------------------------------------------------
atlas_webapi_version <- function() {
  r <- tryCatch(atlas_curl_json("GET", paste0(atlas_base_url(), "/info")),
                error = function(e) NULL)
  if (is.null(r) || !grepl("^2", r$code)) return(NA_character_)
  tryCatch(jsonlite::fromJSON(r$body)$version %||% NA_character_,
           error = function(e) NA_character_)
}

# -----------------------------------------------------------------------------
# atlas_preflight_write()
#   Called by the guarded writers before any POST/PUT. On WebAPI >= 3 without
#   ATLAS_API_KEY it stops with an explanation instead of letting the writes
#   fail one by one with 401/403. Prints the target and version (never the key).
# -----------------------------------------------------------------------------
atlas_preflight_write <- function() {
  v <- atlas_webapi_version()
  major <- suppressWarnings(as.integer(sub("\\..*$", "", v)))
  cat(sprintf("Target WebAPI: %s (version %s; API key %s)\n", atlas_base_url(),
              ifelse(is.na(v), "unknown", v),
              ifelse(nzchar(atlas_api_key()), "set", "not set")))
  if (!is.na(major) && major >= 3 && !nzchar(atlas_api_key())) {
    stop(paste0(
      "This instance runs WebAPI ", v, ", which requires authentication for writes.\n",
      "Create a personal API key in that ATLAS instance and set ATLAS_API_KEY in .env."),
      call. = FALSE)
  }
  invisible(v)
}
