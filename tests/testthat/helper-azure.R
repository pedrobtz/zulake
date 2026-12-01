# Helpers for the Azure tests: the request fake (test-azure.R), the cassette
# router (test-azure.R, replaying what test-azure-emulator.R recorded), and
# Azurite (test-azure-emulator.R, tools/azurite/upload.R). Here, not in a
# test file, because the suite shuffles every top-level expression of a test
# file. tools/azurite/upload.R sources this file, so it uses nothing from
# testthat at file scope.

# ---- tokens ------------------------------------------------------------------

# Unsigned JWTs for Azurite's `--oauth basic`, which checks the audience, the
# issuer's form and the expiry, but not the signature (design D13). They are
# fixed, so cassettes recorded with them can be searched for them. None of
# them is a credential anywhere: Azurite is the only service that accepts
# the first, and it holds only the fixture tables.
#
#   aud https://storage.azure.com, iss https://sts.windows.net/<zero tenant>/,
#   exp 2100-01-01 (the good one), 2025-11-26 (expired), or aud
#   https://example.com (wrong audience).
azurite_token <- paste0(
  "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.",
  "eyJhdWQiOiJodHRwczovL3N0b3JhZ2UuYXp1cmUuY29tIiwiaXNzIjoiaHR0cHM6Ly9zdHMud2luZG93cy5uZXQvMDAwMDAwMDAtMDAw",
  "MC0wMDAwLTAwMDAtMDAwMDAwMDBhMmE3LyIsIm5iZiI6MTc2NDExNTIwMCwiaWF0IjoxNzY0MTE1MjAwLCJleHAiOjQxMDI0NDQ4MDAs",
  "Im9pZCI6Inp1bGFrZS10ZXN0In0.",
  "enVsYWtlLWF6dXJpdGUtdGVzdC10b2tlbi1ub3QtYS1zaWduYXR1cmU"
)
azurite_token_expired <- paste0(
  "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.",
  "eyJhdWQiOiJodHRwczovL3N0b3JhZ2UuYXp1cmUuY29tIiwiaXNzIjoiaHR0cHM6Ly9zdHMud2luZG93cy5uZXQvMDAwMDAwMDAtMDAw",
  "MC0wMDAwLTAwMDAtMDAwMDAwMDBhMmE3LyIsIm5iZiI6MTc2NDExNTIwMCwiaWF0IjoxNzY0MTE1MjAwLCJleHAiOjE3NjQxMTg4MDAs",
  "Im9pZCI6Inp1bGFrZS10ZXN0In0.",
  "enVsYWtlLWF6dXJpdGUtZXhwaXJlZC10b2tlbg"
)
azurite_token_wrong_audience <- paste0(
  "eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9.",
  "eyJhdWQiOiJodHRwczovL2V4YW1wbGUuY29tIiwiaXNzIjoiaHR0cHM6Ly9zdHMud2luZG93cy5uZXQvMDAwMDAwMDAtMDAwMC0wMDAw",
  "LTAwMDAtMDAwMDAwMDBhMmE3LyIsIm5iZiI6MTc2NDExNTIwMCwiaWF0IjoxNzY0MTE1MjAwLCJleHAiOjQxMDI0NDQ4MDAsIm9pZCI6",
  "Inp1bGFrZS10ZXN0In0.",
  "enVsYWtlLWF6dXJpdGUtd3JvbmctYXVkaWVuY2U"
)

# The pieces of a token a leak would show, however it was cut: the whole
# token, each of its three parts, and the bearer header value.
token_pieces <- function(token) {
  c(token, strsplit(token, ".", fixed = TRUE)[[1L]], paste("Bearer", token))
}

# ---- Azurite -------------------------------------------------------------------

# The test-azure-emulator.R environment, set by .github/workflows/azure-emulator.yaml
# (and by hand, tools/azurite/README.md):
#   ZULAKE_AZURITE_ENDPOINT  Azurite's blob endpoint with the account, e.g.
#                            https://127.0.0.1:10000/devstoreaccount1
#   ZULAKE_AZURITE_CA        the PEM file of the CA that signed its certificate
#   ZULAKE_AZURITE_ANSWERS   deltalake's answers for the same containers
#                            (tools/oracle/azurite.py)
#   ZULAKE_RECORD_CASSETTES  optional: a directory to record cassettes into
azurite_endpoint <- function() Sys.getenv("ZULAKE_AZURITE_ENDPOINT")

azurite_container <- "fixtures"
azurite_account <- "devstoreaccount1"

# A zuhttp client that trusts Azurite's certificate and returns every status.
azurite_client <- function(transport = NULL) {
  tls <- zuhttp::zu_tls(ca_extra = Sys.getenv("ZULAKE_AZURITE_CA"))
  if (is.null(transport)) {
    zuhttp::zu_client(tls = tls, check = FALSE)
  } else {
    zuhttp::zu_client(tls = tls, check = FALSE, transport = transport)
  }
}

# Percent-encodes a blob name for a URL path, byte by byte, keeping only
# RFC 3986's unreserved characters and "/". Written apart from zulake's own
# encoder, so that the two check each other. (utils::URLencode() leaves "%"
# as it is, which turns a file named "a%20b" into the blob "a b".)
blob_url_path <- function(name) {
  bytes <- charToRaw(enc2utf8(name))
  chars <- rawToChar(bytes, multiple = TRUE)
  keep <- bytes %in% charToRaw("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
  paste0(ifelse(keep, chars, paste0("%", toupper(as.character(bytes)))), collapse = "")
}

# Uploads every file under `dir` to `container` (created if needed), each as
# the blob `<prefix>/<path relative to dir>`, with the token above.
azurite_upload <- function(dir, container, prefix, endpoint = azurite_endpoint(), client = azurite_client()) {
  headers <- c(Authorization = paste("Bearer", azurite_token), `x-ms-version` = "2023-11-03")
  r <- zuhttp::zu_put(paste0(endpoint, "/", container), query = list(restype = "container"),
                      headers = headers, client = client)
  if (!zuhttp::zu_resp_status(r) %in% c(201L, 409L)) {
    stop("cannot create container ", container, ": HTTP ", zuhttp::zu_resp_status(r), call. = FALSE)
  }
  files <- list.files(dir, recursive = TRUE, all.files = TRUE, no.. = TRUE)
  for (f in files) {
    name <- paste0(prefix, "/", f)
    r <- zuhttp::zu_put(
      paste0(endpoint, "/", container, "/", blob_url_path(name)),
      headers = c(headers, `x-ms-blob-type` = "BlockBlob"),
      body = readBin(file.path(dir, f), "raw", file.size(file.path(dir, f))),
      client = client
    )
    if (zuhttp::zu_resp_status(r) != 201L) {
      stop("cannot upload ", name, ": HTTP ", zuhttp::zu_resp_status(r), call. = FALSE)
    }
  }
  invisible(length(files))
}

# The URI of a fixture table uploaded to Azurite, in one of the three forms.
azurite_uri <- function(table, form = "abfss") {
  switch(form,
    abfss = sprintf("abfss://%s@%s.dfs.core.windows.net/%s", azurite_container, azurite_account, table),
    dfs = sprintf("https://%s.dfs.core.windows.net/%s/%s", azurite_account, azurite_container, table),
    blob = sprintf("https://%s.blob.core.windows.net/%s/%s", azurite_account, azurite_container, table)
  )
}

local_azurite <- function(env = parent.frame()) {
  testthat::skip_if(!nzchar(azurite_endpoint()), "Azurite is not set up (ZULAKE_AZURITE_ENDPOINT)")
  withr::local_options(
    zulake.azure_endpoint = azurite_endpoint(), zulake.azure_client = azurite_client(),
    .local_envir = env
  )
}

# What zulake says about a snapshot, minus what depends on where the table
# is: the `uri` columns (the root differs), and the log's file times and the
# commit times taken from them (Azurite gives each blob its upload time).
snapshot_answers <- function(tbl) {
  files <- suppressWarnings(lake_files(tbl))
  files$uri <- NULL
  log <- lake_log(tbl)
  log$modification_time <- NULL
  dv <- if (requireNamespace("zuroar", quietly = TRUE)) lake_deletion_vectors(tbl) else lake_deletion_vectors(tbl, rows = FALSE)
  dv$uri <- NULL
  history <- lake_history(tbl)
  history$timestamp <- NULL
  list(
    version = lake_version(tbl), schema = lake_schema(tbl), protocol = lake_protocol(tbl),
    metadata = lake_metadata(tbl), properties = lake_properties(tbl), files = files,
    removed = lake_removed(tbl), transactions = lake_transactions(tbl), domains = lake_domains(tbl),
    history = history, log = log, versions = lake_versions(tbl)$version,
    count = suppressWarnings(lake_count(tbl)), deletion_vectors = dv,
    read = if (requireNamespace("zuroar", quietly = TRUE) || !nrow(dv)) collect_warnings(lake_read(tbl))
  )
}

open_or_class <- function(uri, version, credentials = NULL) {
  tryCatch(lake_open(uri, version = version, credentials = credentials), zulake_error = function(e) class(e)[1L])
}

# The session cassette_tables are recorded and replayed with: open, files,
# read and deletion vectors of the latest version, from one lake_open(),
# whose download cache starts empty, so that every data file is requested.
cassette_session <- function(table) {
  tbl <- lake_open(azurite_uri(table), credentials = function() azurite_token)
  dv_ok <- requireNamespace("zuroar", quietly = TRUE)
  files <- suppressWarnings(lake_files(tbl))
  files$uri <- NULL
  list(
    version = lake_version(tbl),
    files = files,
    read = if (dv_ok || all(tbl$files$deletion_vector_id == "")) lake_read(tbl),
    rows = if (dv_ok) lake_deletion_vectors(tbl)$rows
  )
}

# The credential registry (azure.R) as a new R session finds it: no entry,
# no nonce, no counter, until `env` ends, when the session's own come back.
local_fresh_credential_registry <- function(env = parent.frame()) {
  ns <- asNamespace("zulake")
  envs <- Filter(Negate(is.null), list(ns$credential_env, ns$credential_state))
  saved <- lapply(envs, function(e) mget(ls(e, all.names = TRUE), envir = e))
  for (e in envs) rm(list = ls(e, all.names = TRUE), envir = e)
  withr::defer({
    for (i in seq_along(envs)) {
      rm(list = ls(envs[[i]], all.names = TRUE), envir = envs[[i]])
      list2env(saved[[i]], envir = envs[[i]])
    }
  }, envir = env)
}

# Expect no piece of `token` (token_pieces()) in `x`: in its serialization,
# which reaches every field of a condition, a snapshot or a cassette's
# interactions, and in what it prints.
expect_no_token <- function(x, token, label = NULL) {
  bytes <- serialize(x, NULL)
  text <- paste(utils::capture.output(print(x)), collapse = "\n")
  if (inherits(x, "condition")) text <- paste(text, conditionMessage(x))
  for (p in token_pieces(token)) {
    found <- length(grepRaw(p, bytes, fixed = TRUE)) > 0L
    where <- if (found) paste0(" (at ", token_path(x, p), "; environments serialized: ", serialized_envs(x), ")") else ""
    testthat::expect_false(found,
                           label = paste0(label %||% "the serialization", " holds the token piece ", substr(p, 1, 12), where))
    testthat::expect_false(grepl(p, text, fixed = TRUE),
                           label = paste(label %||% "the printed form", "holds the token piece", substr(p, 1, 12)))
  }
  invisible(x)
}

# The bindings of every environment serialize() writes for `x`, promise
# environments included, for a failure message.
serialized_envs <- function(x) {
  envs <- list()
  serialize(x, NULL, refhook = function(e) {
    if (is.environment(e)) envs[[length(envs) + 1L]] <<- paste(utils::head(ls(e, all.names = TRUE), 8), collapse = ",")
    NULL
  })
  paste(unique(unlist(envs)), collapse = " | ")
}

# Where in `x` the string `piece` is, for a failure message: a path of
# names, environments shown by their bindings, attributes as @name.
token_path <- function(x, piece) {
  seen <- new.env()
  walk <- function(v, path, depth) {
    if (depth > 40L) return(NULL)
    if (is.character(v)) {
      return(if (any(grepl(piece, v, fixed = TRUE))) path)
    }
    if (is.environment(v)) {
      if (isNamespace(v) || identical(v, globalenv()) || identical(v, emptyenv()) || identical(v, baseenv())) return(NULL)
      key <- format(v)
      if (!is.null(seen[[key]])) return(NULL)
      seen[[key]] <- TRUE
      for (nm in ls(v, all.names = TRUE)) {
        b <- if (bindingIsActive(nm, v)) NULL else get(nm, envir = v, inherits = FALSE)
        hit <- walk(b, paste0(path, "$<env>", nm), depth + 1L)
        if (!is.null(hit)) return(hit)
      }
      return(walk(parent.env(v), paste0(path, "$<parent>"), depth + 1L))
    }
    if (is.function(v)) {
      hit <- walk(environment(v), paste0(path, "<closure env>"), depth + 1L)
      if (!is.null(hit)) return(hit)
    }
    if (is.list(v) || is.pairlist(v)) {
      nms <- names(v) %||% rep("", length(v))
      for (i in seq_along(v)) {
        hit <- walk(v[[i]], paste0(path, "$", if (nzchar(nms[i])) nms[i] else i), depth + 1L)
        if (!is.null(hit)) return(hit)
      }
    }
    for (a in setdiff(names(attributes(v)), c("names", "class", "row.names"))) {
      hit <- walk(attr(v, a, exact = TRUE), paste0(path, "@", a), depth + 1L)
      if (!is.null(hit)) return(hit)
    }
    NULL
  }
  walk(x, "x", 0L) %||% "not found by walking"
}

# ---- the request fake ------------------------------------------------------------

# An HTTP date as Azure writes one, in English whatever the locale.
http_date <- function(time) {
  lt <- as.POSIXlt(time, tz = "UTC")
  days <- c("Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat")
  months <- c("Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec")
  sprintf("%s, %02d %s %04d %02d:%02d:%02d GMT", days[lt$wday + 1L], lt$mday, months[lt$mon + 1L],
          lt$year + 1900L, lt$hour, lt$min, as.integer(lt$sec))
}

xml_escape <- function(x) {
  x <- gsub("&", "&amp;", x, fixed = TRUE)
  x <- gsub("<", "&lt;", x, fixed = TRUE)
  x <- gsub(">", "&gt;", x, fixed = TRUE)
  gsub("\"", "&quot;", x, fixed = TRUE)
}

# Percent-decoding, written apart from zulake's.
url_decode <- function(x) {
  vapply(x, function(s) {
    bytes <- charToRaw(s)
    out <- raw()
    i <- 1L
    while (i <= length(bytes)) {
      if (bytes[i] == as.raw(0x25) && i + 2L <= length(bytes)) {
        out <- c(out, as.raw(strtoi(rawToChar(bytes[(i + 1L):(i + 2L)]), 16L)))
        i <- i + 3L
      } else {
        out <- c(out, bytes[i])
        i <- i + 1L
      }
    }
    txt <- rawToChar(out)
    Encoding(txt) <- "UTF-8"
    txt
  }, "", USE.NAMES = FALSE)
}

# A Blob service that serves the files under `root` as the blobs of the
# container `container` of every account, and records every request in
# `log` (an environment; `log$requests` is a list of method, url, host,
# path (the decoded blob path after the container), query (named list,
# decoded), headers (named, lower-case names), timeout (the seconds
# zuhttp was given) and redirects (the redirects it may follow)).
#
#   page_size     blobs per List Blobs page; NextMarker is opaque ("page-<n>")
#   auth          function(authorization header or NULL), or function(header,
#                 host), returning NULL to serve, or a status to answer
#                 with (401, 403)
#   override      function(request record) returning a zu_response to send
#                 instead, or NULL
#   max_requests  requests the fake serves; one more is an R error, so a
#                 loop that never ends fails its test instead of hanging it
#                 (#45)
#
# A path segment that is empty, "." or ".." is an R error too: Azure would
# not serve it as the file under `root` it names (#62).
azure_fake <- function(root, log, container = "lake", page_size = 1000L, auth = NULL, override = NULL,
                       max_requests = 10000L) {
  log$requests <- list()
  zuhttp::zu_mock_transport(function(req) {
    if (length(log$requests) >= max_requests) {
      stop(sprintf("the Azure fake was sent more than %d requests", max_requests), call. = FALSE)
    }
    url <- req$url
    m <- regmatches(url, regexec("^https://([^/]+)(/[^?]*)?(?:[?](.*))?$", url, perl = TRUE))[[1L]]
    host <- m[2L]
    raw_path <- sub("^/", "", m[3L])
    query <- list()
    if (nzchar(m[4L])) {
      for (kv in strsplit(m[4L], "&", fixed = TRUE)[[1L]]) {
        kv <- strsplit(kv, "=", fixed = TRUE)[[1L]]
        query[[url_decode(kv[1L])]] <- url_decode(if (length(kv) > 1L) paste(kv[-1L], collapse = "=") else "")
      }
    }
    headers <- req$headers
    names(headers) <- tolower(names(headers))
    segments <- strsplit(raw_path, "/", fixed = TRUE)[[1L]]
    # Path-style, as Azurite's: the account is the first segment.
    if (!grepl("[.]blob[.]core[.]windows[.]net$", host)) {
      host <- paste0(host, "/", segments[1L])
      segments <- segments[-1L]
    }
    rec <- list(
      method = req$method, url = url, host = host,
      container = url_decode(segments[1L]),
      path = paste(url_decode(segments[-1L]), collapse = "/"),
      query = query, headers = as.list(headers), timeout = req$policy$timeout,
      redirects = req$policy$redirects
    )
    log$requests[[length(log$requests) + 1L]] <- rec
    decoded <- url_decode(segments)
    if (length(segments) && any(decoded[-1L] %in% c("", ".", "..") | endsWith(raw_path, "/"))) {
      stop("the Azure fake was sent a blob path with an empty, \".\" or \"..\" segment: ", url, call. = FALSE)
    }
    if (is.function(override)) {
      out <- override(rec)
      if (!is.null(out)) return(out)
    }
    if (is.function(auth)) {
      status <- if (length(formals(auth)) >= 2L) auth(rec$headers$authorization, rec$host) else auth(rec$headers$authorization)
      if (!is.null(status)) {
        code <- if (status == 401L) "InvalidAuthenticationInfo" else "AuthorizationPermissionMismatch"
        return(zuhttp::zu_response(status, c(`x-ms-error-code` = code)))
      }
    }
    if (!identical(rec$container, container)) {
      return(zuhttp::zu_response(404L, c(`x-ms-error-code` = "ContainerNotFound")))
    }
    if (identical(query$comp, "list")) {
      return(fake_list(root, query, page_size))
    }
    file <- file.path(root, rec$path)
    if (!nzchar(rec$path) || !file.exists(file) || dir.exists(file)) {
      return(zuhttp::zu_response(404L, c(`x-ms-error-code` = "BlobNotFound")))
    }
    size <- file.size(file)
    props <- c(`Content-Length` = format(size, scientific = FALSE), `Last-Modified` = http_date(file.mtime(file)))
    if (req$method == "HEAD") {
      return(zuhttp::zu_response(200L, props))
    }
    bytes <- readBin(file, "raw", size)
    range <- rec$headers$range
    if (is.null(range)) {
      return(zuhttp::zu_response(200L, props, bytes))
    }
    r <- as.numeric(strsplit(sub("^bytes=", "", range), "-", fixed = TRUE)[[1L]])
    if (r[1L] >= size) {
      return(zuhttp::zu_response(416L, c(`x-ms-error-code` = "InvalidRange", `Content-Range` = paste0("bytes */", size))))
    }
    to <- min(r[2L], size - 1)
    zuhttp::zu_response(
      206L,
      c(`Content-Range` = sprintf("bytes %.0f-%.0f/%.0f", r[1L], to, size)),
      bytes[seq(r[1L] + 1, to + 1)]
    )
  })
}

# One List Blobs page over the files under `root`.
fake_list <- function(root, query, page_size) {
  prefix <- query$prefix %||% ""
  files <- list.files(root, recursive = TRUE, all.files = TRUE)
  files <- files[startsWith(files, prefix)]
  rest <- substr(files, nchar(prefix) + 1L, nchar(files))
  entries <- if (identical(query$delimiter, "/")) {
    unique(ifelse(grepl("/", rest, fixed = TRUE), paste0(prefix, sub("/.*$", "/", rest)), files))
  } else {
    files
  }
  entries <- entries[order(entries, method = "radix")]
  start <- if (is.null(query$marker)) 0L else as.integer(sub("^page-", "", query$marker))
  page <- entries[seq_along(entries) > start & seq_along(entries) <= start + page_size]
  more <- start + page_size < length(entries)
  items <- vapply(page, function(e) {
    if (endsWith(e, "/")) {
      return(sprintf("<BlobPrefix><Name>%s</Name></BlobPrefix>", xml_escape(e)))
    }
    f <- file.path(root, e)
    sprintf(
      paste0("<Blob><Name>%s</Name><Properties><Last-Modified>%s</Last-Modified>",
             "<Etag>0x1</Etag><Content-Length>%s</Content-Length><BlobType>BlockBlob</BlobType>",
             "</Properties><Metadata /></Blob>"),
      xml_escape(e), http_date(file.mtime(f)), format(file.size(f), scientific = FALSE)
    )
  }, "")
  body <- paste0(
    "<?xml version=\"1.0\" encoding=\"utf-8\"?><EnumerationResults ServiceEndpoint=\"https://x/\" ",
    "ContainerName=\"c\"><Prefix>", xml_escape(prefix), "</Prefix>",
    if (!is.null(query$marker)) paste0("<Marker>", query$marker, "</Marker>"),
    "<Delimiter>/</Delimiter><Blobs>", paste(items, collapse = ""), "</Blobs>",
    if (more) sprintf("<NextMarker>page-%d</NextMarker>", start + page_size) else "<NextMarker />",
    "</EnumerationResults>"
  )
  zuhttp::zu_response(200L, c(`Content-Type` = "application/xml"), charToRaw(enc2utf8(body)))
}

# An azure_fake() override that serves the blob whose path ends with
# `suffix` cut short, as a server that closes the connection early sends
# it, with no Content-Length (zuhttp accepts that body): without its last
# line, or its first half for a file of one line or a Parquet file (#122).
cut_blob <- function(root, suffix) {
  function(r) {
    if (r$method != "GET" || identical(r$query$comp, "list") || !endsWith(r$path, suffix)) {
      return(NULL)
    }
    f <- file.path(root, r$path)
    bytes <- readBin(f, "raw", file.size(f))
    ends <- which(bytes == as.raw(10L))
    keep <- if (length(ends) >= 2L && !endsWith(f, ".parquet")) ends[length(ends) - 1L] else length(bytes) %/% 2L
    zuhttp::zu_response(200L, c(`Last-Modified` = http_date(file.mtime(f))), bytes[seq_len(keep)])
  }
}

# The first condition in the `parent` chain of `e` (itself included) of
# class `class`, or NULL.
cause_of_class <- function(e, class) {
  while (!is.null(e) && !inherits(e, class)) e <- e$parent
  e
}

# The fake's URI for a fixture table, in one of the three forms, account
# "acct" and container "lake".
fake_uri <- function(table, form = "abfss") {
  switch(form,
    abfss = paste0("abfss://lake@acct.dfs.core.windows.net/", table),
    dfs = paste0("https://acct.dfs.core.windows.net/lake/", table),
    blob = paste0("https://acct.blob.core.windows.net/lake/", table)
  )
}

fake_root <- function() file.path(fixture_dir(), "tables")

# The requests `log` recorded as storage calls ("list _delta_log/", "get
# <path>", "get_range <path>", "head <path>", paths relative to `table`),
# as recording_storage() writes them.
fake_calls <- function(log, table) {
  strip <- function(x) substring(x, nchar(table) + 2L)
  vapply(log$requests, function(r) {
    if (identical(r$query$comp, "list")) {
      paste("list", strip(r$query$prefix))
    } else if (r$method == "HEAD") {
      paste("head", strip(r$path))
    } else if (!is.null(r$headers$range)) {
      paste("get_range", strip(r$path))
    } else {
      paste("get", strip(r$path))
    }
  }, "")
}

# A zuhttp client over `transport`, for option zulake.azure_client.
fake_client <- function(transport) zuhttp::zu_client(transport = transport)

# Options for a test that reaches the fake: its client, and no endpoint
# override, so that requests go to <account>.blob.core.windows.net.
local_azure_fake <- function(transport, env = parent.frame()) {
  withr::local_options(zulake.azure_client = fake_client(transport), zulake.azure_endpoint = NULL, .local_envir = env)
}

# The requests `log` recorded, as a data frame: method, path, and the query
# and headers each as text, for comparisons.
fake_requests <- function(log) {
  reqs <- log$requests
  data.frame(
    method = vapply(reqs, function(r) r$method, ""),
    path = vapply(reqs, function(r) r$path, ""),
    stringsAsFactors = FALSE
  )
}

# ---- cassettes ---------------------------------------------------------------------

# A transport that sends each request through the cassette `name` in `dir`,
# or, for a request with a Range header, through the cassette
# `<name>-range-<from>-<to>`: a cassette key ignores Range
# (pedrobtz/zuhttp#353), so two ranges of one blob need two cassettes.
# A recording cassette sends on through `transport` (the network when
# NULL), with `tls`.
cassette_router <- function(dir, name, mode, transport = NULL, tls = NULL) {
  zuhttp::zu_mock_transport(function(req) {
    headers <- req$headers
    range <- headers[tolower(names(headers)) == "range"]
    cassette <- if (length(range)) {
      paste0(name, "-range-", gsub("[^0-9]+", "-", sub("^bytes=", "", range[[1L]])))
    } else {
      name
    }
    cassette <- if (is.null(transport)) {
      zuhttp::zu_cassette_transport(dir, cassette, mode = mode)
    } else {
      zuhttp::zu_cassette_transport(dir, cassette, mode = mode, transport = transport)
    }
    zuhttp::zu_perform(req, client = zuhttp::zu_client(transport = cassette, check = FALSE, tls = tls))
  })
}

# The condition `expr` raises, which must be of class `class`. Not
# expect_error()'s value, which carries testthat's trace of the call.
catch_error <- function(expr, class) {
  e <- tryCatch(expr, error = function(e) e)
  testthat::expect_s3_class(e, class)
  e
}

cassette_dir <- function() testthat::test_path("fixtures", "cassettes")

# The serialization version of an .rds file (2 or 3), read from its header
# ("X\n", then the version as a big-endian integer), compressed or not.
rds_version <- function(file) {
  con <- gzfile(file, "rb")
  on.exit(close(con))
  stopifnot(identical(readBin(con, "raw", 2L), charToRaw("X\n")))
  readBin(con, "integer", 1L, size = 4L, endian = "big")
}

# The cassettes in `dir` saved again in serialization version 2, with the
# same interactions. zuhttp records them in version 3, which makes R CMD
# build add (and R-devel announce, even with Depends: R (>= 3.5.0)) a
# dependency on R >= 3.5.0 (#37, #65). Called after recording
# (test-azure-emulator.R; tools/azurite/README.md).
cassettes_to_version2 <- function(dir) {
  for (f in list.files(dir, pattern = "[.]rds$", full.names = TRUE)) {
    x <- readRDS(f)
    saveRDS(x, f, version = 2L, compress = FALSE)
    stopifnot(identical(readRDS(f), x))
  }
  invisible(dir)
}

# The tables whose open, read and deletion vectors test-azure-emulator.R
# records as cassettes and test-azure.R replays.
cassette_tables <- c("zl-basic", "zl-partitioned", "table-with-dv-small")

`%||%` <- function(x, y) if (is.null(x)) y else x

# ---- the live suite ------------------------------------------------------------------

# ZULAKE_AZURE_URI, or a skip when it or ZULAKE_AZURE_TOKEN is unset
# (test-azure-live.R).
live_uri <- function() {
  uri <- Sys.getenv("ZULAKE_AZURE_URI")
  testthat::skip_if(!nzchar(uri) || !nzchar(Sys.getenv("ZULAKE_AZURE_TOKEN")),
                    "no live Azure table (ZULAKE_AZURE_URI and ZULAKE_AZURE_TOKEN)")
  uri
}

# The other two URI forms of an Azure URI.
live_uri_forms <- function(uri) {
  p <- parse_azure_uri(uri)
  path <- if (nzchar(p$path)) paste0("/", p$path) else ""
  forms <- c(
    sprintf("abfss://%s@%s.dfs.core.windows.net%s", p$container, p$account, path),
    sprintf("https://%s.dfs.core.windows.net/%s%s", p$account, p$container, path),
    sprintf("https://%s.blob.core.windows.net/%s%s", p$account, p$container, path)
  )
  setdiff(forms, sub("/+$", "", uri))
}

# ---- a loopback HTTP server --------------------------------------------------

# A plain HTTP server on 127.0.0.1:`port`, in another R process, for as long
# as `env` lives: it records the first line of every request it receives in
# the file it returns, and answers each with `307` to the same path on
# `redirect_to` (a port), or with an empty `200` when that is NULL. Base R
# only (serverSocket()), so that a test of zuhttp's native transport needs
# no other package. NULL when the server cannot be started.
local_loopback_server <- function(port, redirect_to = NULL, env = parent.frame()) {
  dir <- withr::local_tempdir(.local_envir = env)
  log <- file.path(dir, "requests.log")
  stop_file <- file.path(dir, "stop")
  ready <- file.path(dir, "ready")
  script <- file.path(dir, "server.R")
  writeLines(c(
    "args <- commandArgs(TRUE)",
    "port <- as.integer(args[1]); other <- as.integer(args[2]); log <- args[3]; stop_file <- args[4]",
    "srv <- serverSocket(port)",
    "file.create(args[5])",
    "deadline <- Sys.time() + 120",
    "while (!file.exists(stop_file) && Sys.time() < deadline) {",
    "  con <- tryCatch(socketAccept(srv, blocking = TRUE, open = 'r+b', timeout = 1), error = function(e) NULL)",
    "  if (is.null(con)) next",
    "  first <- NULL",
    "  repeat {",
    "    l <- readLines(con, n = 1L, warn = FALSE)",
    "    if (!length(l)) break",
    "    l <- sub('\\r$', '', l)",
    "    if (is.null(first)) first <- l",
    "    if (!nzchar(l)) break",
    "  }",
    "  if (is.null(first)) { close(con); next }",
    "  cat(first, '\\n', sep = '', file = log, append = TRUE)",
    "  target <- sub('^[A-Z]+ ([^ ]+) .*$', '\\\\1', first)",
    "  resp <- if (is.na(other)) {",
    "    'HTTP/1.1 200 OK\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n'",
    "  } else {",
    "    sprintf('HTTP/1.1 307 Temporary Redirect\\r\\nLocation: http://127.0.0.1:%d%s\\r\\nContent-Length: 0\\r\\nConnection: close\\r\\n\\r\\n', other, target)",
    "  }",
    "  writeBin(charToRaw(resp), con)",
    "  close(con)",
    "}"
  ), script)
  rscript <- file.path(R.home("bin"), if (.Platform$OS.type == "windows") "Rscript.exe" else "Rscript")
  system2(rscript, c("--vanilla", shQuote(script), port, if (is.null(redirect_to)) "NA" else redirect_to,
                     shQuote(log), shQuote(stop_file), shQuote(ready)), wait = FALSE, stdout = FALSE, stderr = FALSE)
  withr::defer(file.create(stop_file), envir = env)
  deadline <- Sys.time() + 20
  while (!file.exists(ready) && Sys.time() < deadline) Sys.sleep(0.05)
  if (!file.exists(ready)) return(NULL)
  file.create(log)
  log
}
