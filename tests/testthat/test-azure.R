# The Azure backend (design section 4.1, D3, D4): the requests a
# zu_mock_transport() fake recorded (method, path, query, Range,
# Authorization, x-ms-version), List Blobs pagination, the 401 retry, the
# three URI forms and the refusals, the List Blobs parser, the token's
# absence from everything a user can see or save, and the cassettes
# recorded from Azurite (test-azure-emulator.R), replayed.

test_that("an Azure table makes the same storage calls as a local one, as the fake received them", {
  for (table in c("zl-basic", "zl-partitioned", "table-with-dv-small", "v2-classic-checkpoint-json")) {
    if (table == "table-with-dv-small" && !requireNamespace("zuroar", quietly = TRUE)) next
    env <- new.env()
    storage <- remote_storage(storage_local(fixture_table(table)), env)
    want <- lake_read(snapshot_build(storage, fixture_table(table)))
    want_calls <- env$calls

    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log))
    got <- lake_read(lake_open(fake_uri(table), credentials = function() "tok-1"))
    expect_identical(got, want, label = table)
    expect_identical(fake_calls(log, table), want_calls, label = table)
    for (r in log$requests) {
      expect_identical(r$host, "acct.blob.core.windows.net")
      expect_identical(r$container, "lake")
      expect_identical(r$headers[["x-ms-version"]], "2023-11-03")
      expect_identical(r$headers$authorization, "Bearer tok-1")
      expect_true(r$method %in% c("GET", "HEAD"))
      # azure_timeout, as zuhttp received it: zuhttp enforces it.
      expect_identical(r$timeout, 600)
    }
    # A blob path is percent-encoded byte by byte, and decodes to the file's
    # own name ("p_str=a%20b" is a directory of that name, from the log's
    # "p_str=a%2520b").
    gets <- Filter(function(r) r$method == "GET" && is.null(r$query$comp), log$requests)
    for (r in gets) {
      expect_true(file.exists(file.path(fake_root(), r$path)), label = r$path)
      expect_identical(sub("^https://[^/]+/lake/", "", sub("[?].*$", "", r$url)), blob_url_path(r$path))
      expect_length(r$query, 0L)
    }
  }
})

test_that("List Blobs asks for one directory and follows NextMarker to the last page", {
  table <- "simple_table"
  for (page in c(1L, 2L, 3L, 1000L)) {
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log, page_size = page))
    storage <- storage_for(fake_uri(table), function() "tok")
    got <- storage$list("_delta_log/")
    want <- storage_local(fixture_table(table))$list("_delta_log/")
    expect_identical(got$name, want$name)
    expect_identical(got$size, want$size)
    expect_identical(as.numeric(got$modification_time), floor(as.numeric(want$modification_time)))
    lists <- log$requests
    # _delta_log/ holds five commits and the .tmp/ directory, which is a
    # BlobPrefix and not a file.
    expect_length(lists, ceiling(6 / page))
    for (k in seq_along(lists)) {
      q <- lists[[k]]$query
      expect_identical(q[c("restype", "comp", "prefix", "delimiter", "include")],
                       list(restype = "container", comp = "list", prefix = "simple_table/_delta_log/",
                            delimiter = "/", include = "metadata"))
      expect_identical(q$marker, if (k == 1L) NULL else sprintf("page-%d", (k - 1L) * page))
      expect_identical(lists[[k]]$path, "")
    }
  }
  # `after` filters the listing, in byte order.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, page_size = 2L))
  storage <- storage_for(fake_uri(table), function() "tok")
  expect_identical(storage$list("_delta_log/", after = "00000000000000000002.json")$name,
                   c("00000000000000000003.json", "00000000000000000004.json"))
  expect_error(storage$list("_delta_log/", after = NA_character_), class = "zulake_error_argument")
})

test_that("a listing marker that comes back unchanged is an error, not a loop", {
  log <- new.env()
  body <- paste0(
    "<?xml version=\"1.0\" encoding=\"utf-8\"?><EnumerationResults><Blobs></Blobs>",
    "<NextMarker>again</NextMarker></EnumerationResults>"
  )
  local_azure_fake(azure_fake(fake_root(), log, override = function(r) zuhttp::zu_response(200L, body = body)))
  storage <- storage_for(fake_uri("zl-basic"), function() "tok")
  expect_error(storage$list("_delta_log/"), class = "zulake_error_storage")
  expect_length(log$requests, 2L)
})

test_that("get_range() sends Range for the bytes it asks for, and refuses what Azure cannot give", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  storage <- storage_for(fake_uri("zl-basic"), function() "tok")
  local <- storage_local(fixture_table("zl-basic"))
  name <- "_delta_log/00000000000000000000.json"
  size <- local$head(name)$size
  for (r in list(c(0, 0), c(0, size - 1), c(5, 17), c(size - 1, size - 1))) {
    expect_identical(storage$get_range(name, r[1L], r[2L]), local$get_range(name, r[1L], r[2L]))
    expect_identical(log$requests[[length(log$requests)]]$headers$range, sprintf("bytes=%.0f-%.0f", r[1L], r[2L]))
  }
  # One past the end: the fake (as Azure) gives the bytes there are, which
  # are too few; at the end, 416.
  e <- expect_error(storage$get_range(name, size - 2, size), class = "zulake_error_storage")
  expect_match(conditionMessage(e), sprintf("which has %.0f", size), fixed = TRUE)
  expect_error(local$get_range(name, size - 2, size), class = "zulake_error_storage")
  expect_error(storage$get_range(name, size, size), class = "zulake_error_storage")
  n <- length(log$requests)
  for (bad in list(c(-1, 0), c(3, 2), c(0.5, 1), c(NA, 1), c(0, Inf), c(0, 2^53))) {
    expect_error(storage$get_range(name, bad[1L], bad[2L]), class = "zulake_error_storage")
  }
  expect_length(log$requests, n)
  # A range ends at 2^53 - 1 at most: 2^53 - 2 and 2^53 - 1 go to Azure,
  # which has too few bytes; 2^53 (above) does not.
  for (to in c(2^53 - 2, 2^53 - 1)) {
    e <- expect_error(storage$get_range(name, 0, to), class = "zulake_error_storage")
    expect_match(conditionMessage(e), sprintf("which has %.0f", size), fixed = TRUE)
    expect_identical(log$requests[[length(log$requests)]]$headers$range, sprintf("bytes=0-%.0f", to))
  }
  expect_length(log$requests, n + 2L)
  expect_error(storage$get_range("_delta_log/nope.json", 0, 1), class = "zulake_error_storage")
})

test_that("head() gives size and time, NULL for a missing blob or a directory", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, override = function(r) {
    if (r$path == "zl-basic/dir") {
      zuhttp::zu_response(200L, c(`Content-Length` = "0", `Last-Modified` = "Thu, 26 Nov 2026 16:04:00 GMT",
                                  `x-ms-meta-hdi_isfolder` = "true"))
    }
  }))
  storage <- storage_for(fake_uri("zl-basic"), function() "tok")
  local <- storage_local(fixture_table("zl-basic"))
  name <- "_delta_log/00000000000000000001.json"
  got <- storage$head(name)
  want <- local$head(name)
  expect_identical(got$size, want$size)
  expect_identical(as.numeric(got$modification_time), floor(as.numeric(want$modification_time)))
  expect_s3_class(got$modification_time, "POSIXct")
  expect_null(storage$head("_delta_log/nope.json"))
  expect_null(storage$head("dir"))
  expect_identical(vapply(log$requests, function(r) r$method, ""), rep("HEAD", 3L))
  # Properties without a size or a time are not a file's.
  for (h in list(c(`Last-Modified` = "Thu, 26 Nov 2026 16:04:00 GMT"), c(`Content-Length` = "3"),
                 c(`Content-Length` = "3", `Last-Modified` = "yesterday"))) {
    local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) zuhttp::zu_response(200L, h)))
    expect_error(storage$head("x"), class = "zulake_error_storage")
  }
})

test_that("statuses Azure answers become classed errors with status and code", {
  status <- 500L
  local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
    zuhttp::zu_response(status, c(`x-ms-error-code` = "InternalError"))
  }))
  storage <- storage_for(fake_uri("zl-basic"), function() "tok")
  for (op in list(function() storage$list("_delta_log/"), function() storage$get("x"),
                  function() storage$get_range("x", 0, 1), function() storage$head("x"))) {
    status <- 500L
    e <- expect_error(op(), class = "zulake_error_storage")
    expect_identical(e$status, 500L)
    expect_identical(e$code, "InternalError")
    status <- 403L
    e <- expect_error(op(), class = "zulake_error_auth")
    expect_identical(e$status, 403L)
  }
  # A missing blob, and a missing container: nothing to list, no table.
  local_azure_fake(azure_fake(fake_root(), new.env()))
  e <- expect_error(storage_for(fake_uri("zl-basic"), NULL)$get("nope"), class = "zulake_error_storage")
  expect_identical(e$status, 404L)
  expect_false(lake_is_table("abfss://other@acct.dfs.core.windows.net/zl-basic"))
  expect_error(lake_open("abfss://other@acct.dfs.core.windows.net/zl-basic"), class = "zulake_error_not_table")
  expect_false(lake_is_table(fake_uri("no-such-table")))
  expect_true(lake_is_table(fake_uri("zl-basic")))
})

test_that("a transport failure is a zulake_error_storage that keeps zuhttp's message, not its request", {
  local_azure_fake(zuhttp::zu_mock_transport(function(req) {
    stop(zuhttp::zu_condition("zu_connect_error", "could not connect", url = req$url, request = req))
  }))
  e <- catch_error(lake_open(fake_uri("zl-basic"), credentials = function() "secret-token-xyz"),
                   "zulake_error_storage")
  expect_identical(e$reason, "zu_connect_error")
  expect_match(conditionMessage(e), "could not connect", fixed = TRUE)
  expect_no_token(e, "secret-token-xyz")
})

test_that("a 401 calls credentials() once more and retries with the new token", {
  calls <- 0
  credentials <- function() {
    calls <<- calls + 1
    paste0("tok-", calls)
  }
  # Always 401: credentials() exactly twice, then a classed error.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h) 401L))
  e <- expect_error(lake_open(fake_uri("zl-basic"), credentials = credentials), class = "zulake_error_auth")
  expect_identical(calls, 2)
  expect_identical(e$status, 401L)
  expect_identical(e$code, "InvalidAuthenticationInfo")
  expect_identical(vapply(log$requests, function(r) r$headers$authorization, ""), c("Bearer tok-1", "Bearer tok-2"))

  # 401 for the first token only: one retry, then every later request has
  # the new token, and credentials() is not called again.
  calls <- 0
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h) if (identical(h, "Bearer tok-1")) 401L))
  tbl <- lake_open(fake_uri("zl-basic"), credentials = credentials)
  lake_read(tbl)
  lake_load(tbl)
  expect_identical(calls, 2)
  auth <- vapply(log$requests, function(r) r$headers$authorization, "")
  expect_identical(auth[1:2], c("Bearer tok-1", "Bearer tok-2"))
  expect_true(all(auth[-1L] == "Bearer tok-2"))

  # 403 is not retried.
  calls <- 0
  local_azure_fake(azure_fake(fake_root(), new.env(), auth = function(h) 403L))
  e <- expect_error(lake_open(fake_uri("zl-basic"), credentials = credentials), class = "zulake_error_auth")
  expect_identical(calls, 1)
  expect_identical(e$code, "AuthorizationPermissionMismatch")

  # Without credentials, no Authorization header and no retry.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h) if (!is.null(h)) 401L))
  expect_s3_class(lake_open(fake_uri("zl-basic")), "zulake_table")
  expect_true(all(vapply(log$requests, function(r) is.null(r$headers$authorization), NA)))
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h) 401L))
  expect_error(lake_open(fake_uri("zl-basic")), class = "zulake_error_auth")
  expect_length(log$requests, 1L)
})

test_that("a credentials() that fails on a refresh leaves the snapshot usable once it works again", {
  state <- "ok"
  calls <- 0
  credentials <- function() {
    calls <<- calls + 1
    if (state == "fail") stop("expired login")
    paste0("tok-", calls)
  }
  accept <- "Bearer tok-1"
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h) if (!identical(h, accept)) 401L))
  tbl <- lake_open(fake_uri("zl-basic"), credentials = credentials)
  # Azure stops taking the token, and credentials() fails: a classed error.
  accept <- "none"
  state <- "fail"
  e <- expect_error(lake_load(tbl), class = "zulake_error_auth")
  expect_match(conditionMessage(e), "expired login", fixed = TRUE)
  expect_identical(calls, 2)
  # It works again: the next request refreshes once and goes on.
  state <- "ok"
  accept <- "Bearer tok-3"
  expect_identical(lake_version(lake_load(tbl)), lake_version(tbl))
  expect_identical(calls, 3)
  auth <- vapply(log$requests, function(r) r$headers$authorization, "")
  expect_identical(auth[length(auth)], "Bearer tok-3")
})

test_that("credentials() must return one token, and its failure is a classed error", {
  local_azure_fake(azure_fake(fake_root(), new.env()))
  for (bad in list(NA_character_, "", c("a", "b"), 1, NULL, "tok\nen", character())) {
    e <- expect_error(lake_open(fake_uri("zl-basic"), credentials = function() bad), class = "zulake_error_auth")
  }
  e <- expect_error(lake_open(fake_uri("zl-basic"), credentials = function() stop("no login")),
                    class = "zulake_error_auth")
  expect_match(conditionMessage(e), "no login", fixed = TRUE)
  expect_error(lake_open(fake_uri("zl-basic"), credentials = "tok"), class = "zulake_error_argument")
  # A leading "Bearer " is the header's, not the token's.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  lake_open(fake_uri("zl-basic"), credentials = function() "Bearer tok")
  expect_identical(log$requests[[1L]]$headers$authorization, "Bearer tok")
})

test_that("the token is in no print, condition, field, serialized snapshot or cassette", {
  token <- paste0("eyJ0eXAiOiJKV1QifQ.", "c2VjcmV0LXRva2VuLXBheWxvYWQ", ".c2lnbmF0dXJlLWZvci16dWxha2U")
  # The closure holds the token as a value of its own environment, as a
  # user's `function() tok` does.
  credentials <- local({
    tok <- token
    function() tok
  })
  local_azure_fake(azure_fake(fake_root(), new.env(), auth = function(h) {
    if (!identical(h, paste("Bearer", token))) 401L
  }))
  tbl <- lake_open(fake_uri("table-with-dv-small"), credentials = credentials)
  # A saved snapshot writes three environments: its backend's frame, the
  # credential handle and its download cache (file paths only), whether or
  # not the package keeps its source (with it kept, srcrefs once reached
  # the loader's environments and the credential registry: CI, Stage 6).
  expect_identical(serialized_envs(tbl), "blob,get,get_range,handle,head,list_files,loc,name | id,root | files")
  expect_no_token(tbl, token, "the snapshot")
  expect_no_token(lake_load(tbl, version = 0), token, "a reloaded snapshot")
  expect_no_token(utils::capture.output(print(tbl), format(tbl), str(tbl)), token, "the print")
  outputs <- list(
    lake_files(tbl), lake_log(tbl), lake_history(tbl), lake_versions(tbl), lake_summary(tbl),
    lake_metadata(tbl), lake_protocol(tbl), lake_removed(tbl), lake_checkpoints(tbl)
  )
  if (requireNamespace("zuroar", quietly = TRUE)) {
    outputs <- c(outputs, list(lake_read(tbl), lake_deletion_vectors(tbl)))
  }
  expect_no_token(outputs, token, "the inspection frames")

  # Every condition the backend raises, each with every field.
  conditions <- list()
  catch <- function(expr) {
    conditions[[length(conditions) + 1L]] <<- tryCatch(expr, error = function(e) e)
  }
  storage <- tbl$storage
  catch(storage$get("nope"))
  catch(storage$get_range("_delta_log/00000000000000000000.json", 1e6, 1e6 + 1))
  catch(storage$get_range("_delta_log/00000000000000000000.json", -1, 0))
  status <- 401L
  local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
    zuhttp::zu_response(status, c(`x-ms-error-code` = "InvalidAuthenticationInfo"))
  }))
  catch(lake_load(tbl))
  status <- 403L
  catch(lake_open(fake_uri("zl-basic"), credentials = credentials))
  status <- 500L
  catch(storage$head("x"))
  local_azure_fake(zuhttp::zu_mock_transport(function(req) {
    stop(zuhttp::zu_condition("zu_tls_certificate_error", "certificate", url = req$url, request = req))
  }))
  catch(lake_open(fake_uri("zl-basic"), credentials = credentials))
  catch(lake_open(paste0(fake_uri("zl-basic"), "?sig=", token), credentials = credentials))
  catch(lake_open(sub("abfss://", paste0("abfss://", token, "@"), fake_uri("zl-basic"))))
  catch(lake_open(fake_uri("zl-basic"), credentials = function() c(token, token)))
  catch(lake_open(fake_uri("zl-basic"), credentials = function() paste0(token, "\n")))
  expect_length(conditions, 11L)
  for (e in conditions) {
    expect_s3_class(e, "zulake_error")
    expect_no_token(e, token, paste("a", class(e)[1L], "condition"))
  }

  # A cassette recorded with the token, through the router, holds none of
  # it, nor do the cassettes in the package.
  dir <- withr::local_tempdir()
  local_azure_fake(cassette_router(dir, "t", "record", transport = azure_fake(fake_root(), new.env())))
  lake_read(lake_open(fake_uri("zl-basic"), credentials = credentials))
  files <- list.files(dir, full.names = TRUE)
  expect_length(files, 1L)
  expect_no_token(readRDS(files), token, "a cassette recorded here")
  shipped <- list.files(cassette_dir(), pattern = "[.]rds$", full.names = TRUE)
  expect_gte(length(shipped), length(cassette_tables))
  for (f in shipped) expect_no_token(readRDS(f), azurite_token, basename(f))
})

test_that("a snapshot keeps no credentials: restored in another session it asks for lake_open()", {
  calls <- 0
  local_azure_fake(azure_fake(fake_root(), new.env()))
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() {
    calls <<- calls + 1
    "tok"
  })
  # In this session, an unserialized copy still reaches the credentials.
  copy <- unserialize(serialize(tbl, NULL))
  expect_identical(lake_version(lake_load(copy)), lake_version(tbl))
  # Another session has no entry for the handle.
  handle <- tbl$storage$location$handle
  entry <- get(handle$id, envir = credential_env)
  rm(list = handle$id, envir = credential_env)
  withr::defer(assign(handle$id, entry, envir = credential_env))
  expect_error(lake_load(copy), class = "zulake_error_auth")
  expect_identical(calls, 1)
})

test_that("a handle's credentials go when nothing holds the handle", {
  h <- credential_handle(function() "tok", "abfss://lake@acct.dfs.core.windows.net/t")
  id <- h$id
  expect_true(exists(id, envir = credential_env))
  rm(h)
  gc()
  expect_false(exists(id, envir = credential_env))
})

test_that("the three URI forms make the same requests", {
  requests <- lapply(c("abfss", "dfs", "blob"), function(form) {
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log))
    lake_read(lake_open(paste0(fake_uri("zl-partitioned", form), "/"), credentials = function() "tok"))
    lapply(log$requests, function(r) r[c("method", "url", "headers")])
  })
  expect_gt(length(requests[[1L]]), 3L)
  expect_identical(requests[[2L]], requests[[1L]])
  expect_identical(requests[[3L]], requests[[1L]])
  # Upper case in the host is the same account; the path is percent-decoded.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  storage_for("https://ACCT.blob.core.windows.net/lake/zl%2Dbasic", NULL)$list("_delta_log/")
  expect_identical(log$requests[[1L]]$host, "acct.blob.core.windows.net")
  expect_identical(log$requests[[1L]]$query$prefix, "zl-basic/_delta_log/")
  # A table at the root of a container.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  storage_for("abfss://lake@acct.dfs.core.windows.net", NULL)$list("_delta_log/")
  expect_identical(log$requests[[1L]]$query$prefix, "_delta_log/")
})

test_that("other schemes and malformed Azure URIs are refused, and a SAS is not repeated", {
  refused <- c(
    "s3://bucket/table", "gs://bucket/table", "abfs://lake@acct.dfs.core.windows.net/t",
    "wasbs://lake@acct.blob.core.windows.net/t", "http://acct.blob.core.windows.net/lake/t",
    "https://example.com/lake/t", "https://acct.file.core.windows.net/lake/t",
    "https://acct.blob.core.chinacloudapi.cn/lake/t", "file:///tmp/t", "az://lake/t",
    "https://acct.blob.core.windows.net", "https://acct.blob.core.windows.net/",
    "abfss://@acct.dfs.core.windows.net/t", "abfss://lake@.dfs.core.windows.net/t",
    "abfss://lake@acct.blob.core.windows.net/t",
    "abfss://lake@acct.dfs.core.windows.net/a//b", "abfss://lake@acct.dfs.core.windows.net/a/../b",
    "abfss://lake@acct.dfs.core.windows.net/./b",
    "https://acct.blob.core.windows.net/lake/t?sv=2023&sig=SECRETSIG",
    "https://acct.blob.core.windows.net/lake/t#frag",
    "https://user:SECRETPW@acct.blob.core.windows.net/lake/t",
    "abfss://user:SECRETPW@lake@acct.dfs.core.windows.net/t",
    # User information where abfss has its container (#48).
    "abfss://admin:SECRETPW@acct.dfs.core.windows.net/t", "abfss://:SECRETPW@acct.dfs.core.windows.net/t",
    # An empty leading or inner segment, however many (#61).
    "https://acct.blob.core.windows.net/lake//zl-basic", "abfss://lake@acct.dfs.core.windows.net///zl-basic//",
    "abfss://lake@acct.dfs.core.windows.net//zl-basic", "abfss://lake@acct.dfs.core.windows.net/zl-basic//",
    "https://acct.blob.core.windows.net/lake//", "abfss://lake@acct.dfs.core.windows.net//",
    # NUL or invalid UTF-8 once decoded (#49).
    "abfss://lake@acct.dfs.core.windows.net/a%00b", "abfss://lake@acct.dfs.core.windows.net/a%FFb",
    "https://acct.blob.core.windows.net/lake/a%C3%28b"
  )
  local_azure_fake(zuhttp::zu_mock_transport(function(req) stop("no request may be sent")))
  for (uri in refused) {
    e <- catch_error(lake_open(uri), "zulake_error_uri")
    expect_false(grepl("SECRET", conditionMessage(e)), label = uri)
    expect_no_token(e, "SECRETSIG")
    expect_no_token(e, "SECRETPW")
    expect_error(lake_is_table(uri), class = "zulake_error_uri")
  }
  # One trailing separator is not an empty segment.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  for (uri in c(paste0(fake_uri("zl-basic"), "/"), paste0(fake_uri("zl-basic", "blob"), "/"))) {
    expect_true(lake_is_table(uri), label = uri)
  }
})

test_that("an Azure URI with a port is refused, and the message names the port (#92)", {
  local_azure_fake(zuhttp::zu_mock_transport(function(req) stop("no request may be sent")))
  uris <- c(
    "abfss://lake@acct.dfs.core.windows.net:443/t", "https://acct.blob.core.windows.net:443/lake/t",
    "https://acct.dfs.core.windows.net:443/lake/t", "https://acct.blob.core.windows.net:8080/lake/t",
    "abfss://user:SECRETPW@lake@acct.dfs.core.windows.net:443/t"
  )
  for (uri in uris) {
    e <- catch_error(lake_open(uri), "zulake_error_uri")
    port <- sub("^.*[.]net:([0-9]+)/.*$", "\\1", uri)
    expect_identical(e$port, port, label = uri)
    expect_match(conditionMessage(e), sprintf("port %s", port), fixed = TRUE, label = uri)
    expect_false(grepl("cannot open", conditionMessage(e), fixed = TRUE), label = uri)
    expect_no_token(e, "SECRETPW")
  }
  # A host that only looks like Azure's before the port is another scheme's refusal.
  e <- catch_error(lake_open("https://acct.blob.core.windows.net:443@example.com/lake/t"), "zulake_error_uri")
  expect_null(e$port)
})

test_that("account and container names are checked at their limits", {
  local_azure_fake(azure_fake(fake_root(), new.env()))
  ok <- function(account, container) {
    uri <- sprintf("abfss://%s@%s.dfs.core.windows.net/t", container, account)
    !inherits(tryCatch(storage_for(uri, NULL), zulake_error_uri = function(e) e), "error")
  }
  a <- function(n) strrep("a", n)
  expect_identical(vapply(c(2, 3, 24, 25), function(n) ok(a(n), "lake"), NA), c(FALSE, TRUE, TRUE, FALSE))
  expect_identical(vapply(c(2, 3, 63, 64), function(n) ok("acct", a(n)), NA), c(FALSE, TRUE, TRUE, FALSE))
  expect_false(ok("Acct_1", "lake"))
  expect_true(ok("acct", "a-b-c"))
  expect_true(ok("acct", "$root"))
  for (container in c("a--b", "-ab", "ab-", "Lake", "la_ke", "la.ke")) expect_false(ok("acct", container), label = container)
})

test_that("without zulake.azure_client, requests go out with one zuhttp client per session, named zulake", {
  withr::local_options(zulake.azure_client = NULL)
  old <- azure_env$client
  azure_env$client <- NULL
  withr::defer(azure_env$client <- old)
  client <- azure_client()
  expect_s3_class(client, "zu_client")
  expect_s3_class(client$transport, "zu_native_transport")
  expect_identical(client$user_agent, paste0("zulake/", utils::packageVersion("zulake")))
  expect_identical(azure_client(), client)
  withr::local_options(zulake.azure_client = "not a client")
  expect_error(azure_client(), class = "zulake_error_argument")
})

test_that("zulake.azure_endpoint sends every request to a path-style endpoint", {
  log <- new.env()
  withr::local_options(
    zulake.azure_client = fake_client(azure_fake(fake_root(), log)),
    zulake.azure_endpoint = "https://127.0.0.1:10000/devstoreaccount1/"
  )
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() "tok")
  expect_true(all(vapply(log$requests, function(r) startsWith(r$url, "https://127.0.0.1:10000/devstoreaccount1/lake"), NA)))
  # The snapshot's own location is still the URI given.
  expect_identical(tbl$uri, fake_uri("zl-basic"))
  expect_true(all(startsWith(lake_files(tbl)$uri, fake_uri("zl-basic"))))
  withr::local_options(zulake.azure_endpoint = 1)
  expect_error(lake_open(fake_uri("zl-basic")), class = "zulake_error_argument")
  withr::local_options(zulake.azure_endpoint = NULL, zulake.azure_client = "client")
  expect_error(lake_open(fake_uri("zl-basic")), class = "zulake_error_argument")
})

test_that("an absolute Azure path in the log is read with the table's credentials", {
  dir <- withr::local_tempdir()
  src <- fixture_table("zl-basic")
  tbl0 <- lake_open(src)
  files <- lake_files(tbl0, stats = FALSE)
  path <- file.path(dir, "abs")
  # Its data files under another prefix of the container, named by URI.
  dir.create(file.path(dir, "elsewhere"))
  file.copy(file.path(src, files$path), file.path(dir, "elsewhere"))
  lines <- c(protocol_line(), metadata_line(c(id = "long", label = "string", x = "double")),
             vapply(seq_len(nrow(files)), function(i) {
               add_line(paste0("abfss://lake@acct.dfs.core.windows.net/elsewhere/", files$path[i]),
                        size = files$size_bytes[i])
             }, ""))
  write_commit(path, 0, lines)
  log <- new.env()
  local_azure_fake(azure_fake(dir, log, auth = function(h) if (!identical(h, "Bearer tok")) 401L))
  tbl <- lake_open(fake_uri("abs"), credentials = function() "tok")
  got <- lake_read(tbl)
  expect_identical(got[order(got$id), ], lake_read(tbl0)[order(lake_read(tbl0)$id), ], ignore_attr = "row.names")
  gets <- Filter(function(r) startsWith(r$path, "elsewhere/"), log$requests)
  expect_length(gets, nrow(files))
  # On a local table the same path is not readable.
  write_commit(file.path(dir, "local"), 0, lines)
  expect_error(lake_read(lake_open(file.path(dir, "local"))), class = "zulake_error_uri")
})

test_that("an absolute Azure path is read only on the table's own account and container (#76)", {
  dir <- withr::local_tempdir()
  src <- fixture_table("zl-basic")
  files <- lake_files(lake_open(src), stats = FALSE)
  dir.create(file.path(dir, "elsewhere"))
  file.copy(file.path(src, files$path), file.path(dir, "elsewhere"))
  table_at <- function(name, prefix) {
    lines <- c(protocol_line(), metadata_line(c(id = "long", label = "string", x = "double")),
               vapply(seq_len(nrow(files)), function(i) {
                 add_line(paste0(prefix, "elsewhere/", files$path[i]), size = files$size_bytes[i])
               }, ""))
    write_commit(file.path(dir, name), 0, lines)
  }
  log <- new.env()
  local_azure_fake(azure_fake(dir, log))
  # The same account and container in each of the three forms, the host in
  # upper case: read, from that container only.
  same <- c(
    "abfss://lake@ACCT.dfs.core.windows.net/", "https://acct.dfs.core.windows.net/lake/",
    "https://Acct.Blob.Core.Windows.Net/lake/"
  )
  for (k in seq_along(same)) {
    table_at(paste0("same", k), same[k])
    log$requests <- list()
    expect_identical(nrow(lake_read(lake_open(fake_uri(paste0("same", k)), credentials = function() "tok"))), nrow(lake_read(lake_open(src))),
                     label = same[k])
    gets <- Filter(function(r) startsWith(r$path, "elsewhere/"), log$requests)
    expect_length(gets, nrow(files))
    expect_true(all(vapply(gets, function(r) identical(r$host, "acct.blob.core.windows.net"), NA)))
  }
  # Another account, another container, or both: refused before any request
  # leaves for them, with or without credentials.
  other <- c(
    "abfss://lake@otheracct.dfs.core.windows.net/", "https://thirdacct.blob.core.windows.net/lake/",
    "abfss://other@acct.dfs.core.windows.net/", "https://acct.blob.core.windows.net/lake2/",
    "abfss://other@otheracct.dfs.core.windows.net/"
  )
  for (k in seq_along(other)) {
    table_at(paste0("other", k), other[k])
    for (credentials in list(function() "tok", NULL)) {
      tbl <- lake_open(fake_uri(paste0("other", k)), credentials = credentials)
      log$requests <- list()
      expect_error(lake_read(tbl), class = "zulake_error_uri", label = other[k])
      expect_error(lake_count(tbl, footers = TRUE), class = "zulake_error_uri", label = other[k])
      expect_length(Filter(function(r) startsWith(r$path, "elsewhere/") || r$host != "acct.blob.core.windows.net",
                           log$requests), 0L)
    }
  }
})

test_that("the List Blobs parser reads Azure's documented answer and refuses others", {
  # The response body example of Azure's List Blobs reference (2023-11-03),
  # cut to the fields zulake reads, with a name that needs escaping.
  xml <- paste0(
    '<?xml version="1.0" encoding="utf-8"?>',
    '<EnumerationResults ServiceEndpoint="https://myaccount.blob.core.windows.net/" ContainerName="mycontainer">',
    "<Prefix>t/_delta_log/</Prefix><Marker>m0</Marker><MaxResults>3</MaxResults><Delimiter>/</Delimiter>",
    "<Blobs>",
    "<Blob><Name>t/_delta_log/00000000000000000000.json</Name><Properties>",
    "<Creation-Time>Wed, 25 Nov 2026 10:00:00 GMT</Creation-Time>",
    "<Last-Modified>Thu, 26 Nov 2026 16:04:00 GMT</Last-Modified><Etag>0x8D</Etag>",
    "<Content-Length>1522</Content-Length><BlobType>BlockBlob</BlobType></Properties>",
    "<Metadata><a>1</a></Metadata></Blob>",
    "<BlobPrefix><Name>t/_delta_log/_sidecars/</Name></BlobPrefix>",
    "<Blob><Name>t/_delta_log/a&amp;b&lt;&#233;&#x20AC;.json</Name><Properties>",
    "<Last-Modified>Mon, 01 Jan 2024 00:00:59 GMT</Last-Modified><Content-Length>0</Content-Length>",
    "</Properties><Metadata /></Blob>",
    '<Blob><Name Encoded="true">t/_delta_log/%01x.json</Name><Properties>',
    "<Last-Modified>Mon, 01 Jan 2024 00:00:00 GMT</Last-Modified><Content-Length>7</Content-Length>",
    "</Properties></Blob>",
    "<Blob><Name>t/_delta_log/dir</Name><Properties>",
    "<Last-Modified>Mon, 01 Jan 2024 00:00:00 GMT</Last-Modified><Content-Length>0</Content-Length>",
    "</Properties><Metadata><hdi_isfolder>true</hdi_isfolder></Metadata></Blob>",
    "</Blobs><NextMarker>2!72!MDAwMDcy</NextMarker></EnumerationResults>"
  )
  page <- parse_blob_list(charToRaw(xml), "_delta_log/")
  expect_identical(page$blobs$name, c(
    "t/_delta_log/00000000000000000000.json", "t/_delta_log/a&b<é€.json", "t/_delta_log/\001x.json"
  ))
  expect_identical(page$blobs$size, c(1522, 0, 7))
  expect_identical(page$blobs$modification_time, c(
    as.numeric(as.POSIXct("2026-11-26 16:04:00", tz = "UTC")),
    as.numeric(as.POSIXct("2024-01-01 00:00:59", tz = "UTC")),
    as.numeric(as.POSIXct("2024-01-01 00:00:00", tz = "UTC"))
  ))
  expect_identical(page$next_marker, "2!72!MDAwMDcy")
  empty <- parse_blob_list(charToRaw("<EnumerationResults><Blobs /><NextMarker /></EnumerationResults>"), "p")
  expect_length(empty$blobs$name, 0L)
  expect_identical(empty$next_marker, NA_character_)
  # A name that looks like markup is a name: only the Blobs element is read
  # for blobs, and NextMarker outside it.
  tricky <- paste0("<EnumerationResults><Blobs><Blob><Name>&lt;NextMarker&gt;x&lt;/NextMarker&gt;</Name>",
                   "<Properties><Last-Modified>Mon, 01 Jan 2024 00:00:00 GMT</Last-Modified>",
                   "<Content-Length>1</Content-Length></Properties></Blob></Blobs><NextMarker/></EnumerationResults>")
  page <- parse_blob_list(charToRaw(tricky), "p")
  expect_identical(page$blobs$name, "<NextMarker>x</NextMarker>")
  expect_identical(page$next_marker, NA_character_)
  # Character references XML does not allow are left as they are.
  expect_identical(xml_decode("a&#0;b&#99999999999;c&#xD800;d&#x10FFFF;e&#x110000;f&unknown;g"),
                   paste0("a&#0;b&#99999999999;c&#xD800;d", intToUtf8(0x10FFFF), "e&#x110000;f&unknown;g"))
  expect_identical(xml_decode("&#1;&#x7F;&amp;amp;"), paste0(intToUtf8(1), intToUtf8(0x7F), "&amp;"))
  bad <- list(
    "", "<html>no</html>", "<EnumerationResults><Blobs>",
    "<EnumerationResults><Blobs><Blob><Properties></Properties></Blob></Blobs></EnumerationResults>",
    "<EnumerationResults><Blobs><Blob><Name>a</Name></Blob></Blobs></EnumerationResults>",
    paste0("<EnumerationResults><Blobs><Blob><Name>a</Name><Properties><Content-Length>x</Content-Length>",
           "<Last-Modified>Mon, 01 Jan 2024 00:00:00 GMT</Last-Modified></Properties></Blob></Blobs></EnumerationResults>"),
    paste0("<EnumerationResults><Blobs><Blob><Name>a</Name><Properties><Content-Length>1</Content-Length>",
           "<Last-Modified>2024-01-01</Last-Modified></Properties></Blob></Blobs></EnumerationResults>")
  )
  for (b in bad) expect_error(parse_blob_list(charToRaw(b), "p"), class = "zulake_error_storage", label = b)
  expect_error(parse_blob_list(as.raw(c(0x3c, 0xff, 0x3e)), "p"), class = "zulake_error_storage")
})

test_that("HTTP dates are read without the locale, and invalid ones are NA", {
  withr::local_locale(c(LC_TIME = "C"))
  expect_identical(parse_http_date("Thu, 26 Nov 2026 16:04:00 GMT"), as.numeric(as.POSIXct("2026-11-26 16:04:00", tz = "UTC")))
  expect_identical(parse_http_date("Thu, 01 Jan 1970 00:00:00 GMT"), 0)
  expect_identical(parse_http_date("Sat, 29 Feb 2025 00:00:00 GMT"), NA_real_)
  expect_identical(parse_http_date("Thu, 29 Feb 2024 23:59:59 GMT"), as.numeric(as.POSIXct("2024-02-29 23:59:59", tz = "UTC")))
  # Hours to 23, minutes to 59, seconds to 60 (a leap second).
  expect_false(is.na(parse_http_date("Thu, 26 Nov 2026 23:59:60 GMT")))
  expect_identical(parse_http_date("Thu, 26 Nov 2026 23:61:00 GMT"), NA_real_)
  expect_identical(parse_http_date("Thu, 26 Nov 2026 23:60:00 GMT"), NA_real_)
  expect_identical(parse_http_date("Thu, 26 Nov 2026 23:59:61 GMT"), NA_real_)
  for (x in list("Thu, 26 Nov 2026 24:00:00 GMT", "Thu, 26 Noe 2026 16:04:00 GMT", "26 Nov 2026 16:04:00 GMT",
                 "Thu, 26 Nov 2026 16:04:00 UTC", NA_character_, "", NULL, c("a", "b"))) {
    expect_identical(parse_http_date(x), NA_real_)
  }
  expect_identical(content_range_total("bytes 0-9/100"), 100)
  expect_identical(content_range_total("bytes */100"), 100)
  expect_identical(content_range_total(character()), NA_real_)
  expect_identical(content_range_total("bytes 0-9/*"), NA_real_)
})

test_that("blob names are percent-encoded by UTF-8 byte, the same way under any locale", {
  names <- c("a b", "p=a%20b", "café", "x/y", "~._-", "€+&?#")
  want <- c("a%20b", "p%3Da%2520b", "caf%C3%A9", "x/y", "~._-", "%E2%82%AC%2B%26%3F%23")
  expect_identical(vapply(names, blob_path_url, "", USE.NAMES = FALSE), want)
  expect_identical(vapply(names, blob_url_path, "", USE.NAMES = FALSE), want)
  expect_identical(url_decode(want), names)
  withr::with_locale(c(LC_CTYPE = "C"), {
    expect_identical(vapply(names, blob_path_url, "", USE.NAMES = FALSE), want)
  })
})

test_that("cassettes recorded from Azurite replay zulake's local answers", {
  withr::local_options(
    zulake.azure_endpoint = paste0("https://127.0.0.1:10000/", azurite_account),
    zulake.azure_client = NULL
  )
  for (table in cassette_tables) {
    if (table == "table-with-dv-small" && !requireNamespace("zuroar", quietly = TRUE)) next
    withr::local_options(zulake.azure_client = zuhttp::zu_client(
      transport = cassette_router(cassette_dir(), table, "replay")
    ))
    got <- cassette_session(table)
    local <- lake_open(fixture_table(table))
    files <- suppressWarnings(lake_files(local))
    files$uri <- NULL
    expect_identical(got$version, lake_version(local), label = table)
    expect_identical(got$files, files, label = table)
    expect_identical(got$read, lake_read(local), label = table)
    if (!is.null(got$rows)) expect_identical(got$rows, lake_deletion_vectors(local)$rows, label = table)
  }
})

test_that("a deletion vector at an absolute Azure path is read with the table's credentials", {
  skip_if_not_installed("zuroar")
  rows <- c(1, 4, 5)
  vec <- dv_bytes(rows)
  dv <- list(storageType = "p", pathOrInlineDv = "abfss://lake@acct.dfs.core.windows.net/elsewhere/dv.bin",
             offset = 1L, sizeInBytes = length(vec), cardinality = length(rows))
  path <- dv_table(dv)
  expect_identical(write_dv_file(file.path(dirname(path), "elsewhere", "dv.bin"), list(vec)), 1)
  log <- new.env()
  local_azure_fake(azure_fake(dirname(path), log, auth = function(h) if (!identical(h, "Bearer tok")) 401L))
  tbl <- lake_open(fake_uri(basename(path)), credentials = function() "tok")
  expect_identical(lake_deletion_vectors(tbl)$rows[[1L]], rows)
  expect_identical(lake_read(tbl)$id, setdiff(0:9, rows) + 0)
  # The vector's bytes, as the fake served them: a range of its blob, with
  # the table's token.
  got <- Filter(function(r) r$path == "elsewhere/dv.bin", log$requests)
  expect_gt(length(got), 0L)
  for (r in got) expect_identical(r$headers$authorization, "Bearer tok")
  ranges <- unlist(lapply(got, function(r) r$headers$range))
  expect_true(sprintf("bytes=1-%.0f", 1 + 4 + length(vec) + 4 - 1) %in% ranges)
})

test_that("a deletion vector on another account or container is refused (#76)", {
  skip_if_not_installed("zuroar")
  for (uri in c("abfss://lake@otheracct.dfs.core.windows.net/elsewhere/dv.bin",
                "https://acct.blob.core.windows.net/other/elsewhere/dv.bin")) {
    dv <- list(storageType = "p", pathOrInlineDv = uri, offset = 1L, sizeInBytes = 20L, cardinality = 3L)
    path <- dv_table(dv)
    log <- new.env()
    local_azure_fake(azure_fake(dirname(path), log))
    tbl <- lake_open(fake_uri(basename(path)), credentials = function() "tok")
    log$requests <- list()
    expect_error(lake_deletion_vectors(tbl), class = "zulake_error_uri", label = uri)
    expect_error(lake_read(tbl), class = "zulake_error_uri", label = uri)
    expect_length(Filter(function(r) grepl("dv.bin", r$path, fixed = TRUE) || r$host != "acct.blob.core.windows.net",
                         log$requests), 0L)
  }
})

test_that("a snapshot restored in another session never sends that session's token (#43)", {
  log <- new.env()
  # Every request's token is its own account's: acct's is tok-saved, any
  # other account's tok-other.
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h, host) {
    want <- if (host == "acct.blob.core.windows.net") "Bearer tok-saved" else "Bearer tok-other"
    if (!is.null(h) && !identical(h, want)) 401L
  }))
  other_uri <- "abfss://lake@other.dfs.core.windows.net/zl-basic"
  for (saved_credentials in list(function() "tok-saved", NULL)) {
    # Session A opens and saves a snapshot; session B, as fresh as A was,
    # opens another account's table, then restores A's snapshot.
    local_fresh_credential_registry()
    saved <- serialize(lake_open(fake_uri("zl-basic"), credentials = saved_credentials), NULL)
    local_fresh_credential_registry()
    other <- lake_open(other_uri, credentials = function() "tok-other")
    log$requests <- list()
    copy <- unserialize(saved)
    expect_error(lake_load(copy), class = "zulake_error_auth")
    expect_error(lake_read(copy), class = "zulake_error_auth")
    expect_length(Filter(function(r) r$host == "acct.blob.core.windows.net", log$requests), 0L)
    # A handle given another live handle's id (as a guess, or a collision)
    # still gets no token: the entry is bound to its own table.
    copy$storage$location$handle$id <- other$storage$location$handle$id
    expect_error(lake_load(copy), class = "zulake_error_auth")
    for (id in list("n", "nonce", NA_character_, 1, NULL)) {
      copy$storage$location$handle$id <- id
      expect_error(lake_load(copy), class = "zulake_error_auth")
    }
    expect_length(log$requests, 0L)
    # B's own table still reads, with B's token.
    expect_s3_class(lake_load(other), "zulake_table")
    expect_true(all(vapply(log$requests, function(r) identical(r$headers$authorization, "Bearer tok-other"), NA)))
  }
  # A handle that is not an environment is no handle.
  expect_error(credential_token(list(id = "x")), class = "zulake_error_auth")
  expect_error(credential_token("x"), class = "zulake_error_auth")
})

test_that("two sessions' handle ids differ, and the session's random stream is untouched (#43)", {
  local_fresh_credential_registry()
  a <- credential_handle(NULL, "abfss://lake@acct.dfs.core.windows.net/t")
  local_fresh_credential_registry()
  b <- credential_handle(NULL, "abfss://lake@acct.dfs.core.windows.net/t")
  expect_false(identical(a$id, b$id))
  expect_match(b$id, "^[0-9a-f]{32}-1$")
  set.seed(42)
  want <- runif(3)
  set.seed(42)
  local_fresh_credential_registry()
  credential_handle(NULL, "x")
  expect_identical(runif(3), want)
  expect_match(random_hex(16L), "^[0-9a-f]{32}$")
  # Without a system generator (Windows), R's, reseeded, and the session's
  # stream left as it was, or left unmade.
  local_mocked_bindings(system_random_bytes = function(n) raw())
  set.seed(7)
  want <- runif(2)
  set.seed(7)
  expect_match(random_hex(16L), "^[0-9a-f]{32}$")
  expect_identical(runif(2), want)
  withr::with_preserve_seed({
    rm(".Random.seed", envir = globalenv())
    random_hex(16L)
    expect_false(exists(".Random.seed", envir = globalenv(), inherits = FALSE))
  })
})

test_that("a listing whose markers cycle is an error, not a loop, whatever the cycle's length (#45)", {
  body <- function(marker) {
    paste0(
      "<?xml version=\"1.0\" encoding=\"utf-8\"?><EnumerationResults><Blobs></Blobs>",
      "<NextMarker>", marker, "</NextMarker></EnumerationResults>"
    )
  }
  for (k in 1:3) {
    markers <- paste0("m", seq_len(k))
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log, max_requests = 50L, override = function(r) {
      at <- if (is.null(r$query$marker)) 0L else match(r$query$marker, markers)
      zuhttp::zu_response(200L, body = body(markers[at %% k + 1L]))
    }))
    storage <- storage_for(fake_uri("zl-basic"), function() "tok")
    expect_error(storage$list("_delta_log/"), class = "zulake_error_storage", label = k)
    # Every marker asked for once, then the repeat seen and refused.
    expect_length(log$requests, k + 1L)
  }
})

test_that("ContainerNotFound after the first page fails the listing, not ends it (#46)", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, page_size = 2L, override = function(r) {
    if (!is.null(r$query$marker)) zuhttp::zu_response(404L, c(`x-ms-error-code` = "ContainerNotFound"))
  }))
  storage <- storage_for(fake_uri("zl-basic"), function() "tok")
  e <- expect_error(storage$list("_delta_log/"), class = "zulake_error_storage")
  expect_identical(e$status, 404L)
  expect_identical(e$code, "ContainerNotFound")
  expect_error(lake_open(fake_uri("zl-basic"), credentials = function() "tok"), class = "zulake_error_storage")
  # On the first page it is still a container with nothing in it.
  expect_false(lake_is_table("abfss://other@acct.dfs.core.windows.net/zl-basic"))
})

test_that("a token is checked after its Bearer prefix is dropped, in any case (#47)", {
  for (bad in c("Bearer ", "Bearer   ", "bearer ", " lead", "tok en", "tok\ten", "Bearer tok en")) {
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log))
    expect_error(lake_open(fake_uri("zl-basic"), credentials = function() bad), class = "zulake_error_auth",
                 label = bad)
    expect_length(log$requests, 0L)
  }
  for (good in c("bearer x", "BEARER x", "Bearer x", "BeArEr   x", "x")) {
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log))
    lake_open(fake_uri("zl-basic"), credentials = function() good)
    expect_identical(unique(vapply(log$requests, function(r) r$headers$authorization, "")), "Bearer x", label = good)
  }
})

test_that("an Azure table's log naming a local file is refused, and no local file is read (#44)", {
  dir <- withr::local_tempdir()
  src <- fixture_table("zl-basic")
  files <- lake_files(lake_open(src), stats = FALSE)
  # The table's data files are on this disk too, at the paths its log names.
  local <- normalizePath(file.path(src, files$path[1L]), winslash = "/")
  local_uri <- if (startsWith(local, "/")) paste0("file://", local) else paste0("file:///", local)
  for (path in c(local, local_uri)) {
    table <- file.path(dir, "abs-local")
    unlink(table, recursive = TRUE)
    write_commit(table, 0, c(protocol_line(), metadata_line(c(id = "long", label = "string", x = "double")),
                             add_line(path, size = files$size_bytes[1L])))
    log <- new.env()
    local_azure_fake(azure_fake(dir, log))
    tbl <- lake_open(fake_uri("abs-local"), credentials = function() "tok")
    expect_error(lake_read(tbl), class = "zulake_error_uri", label = path)
    expect_error(lake_count(tbl, footers = TRUE), class = "zulake_error_uri", label = path)
    expect_error(fetch_file(tbl, 1L), class = "zulake_error_uri", label = path)
    # The same log on local disk reads the file.
    expect_identical(fetch_file(lake_open(table), 1L), local)
  }
})

test_that("an Azure table's deletion vector at a local path is refused (#44)", {
  skip_if_not_installed("zuroar")
  rows <- c(1, 4, 5)
  vec <- dv_bytes(rows)
  local <- normalizePath(withr::local_tempfile(fileext = ".bin"), winslash = "/", mustWork = FALSE)
  write_dv_file(local, list(vec))
  local_uri <- if (startsWith(local, "/")) paste0("file://", local) else paste0("file:///", local)
  for (p in c(local, local_uri)) {
    dv <- list(storageType = "p", pathOrInlineDv = p, offset = 1L, sizeInBytes = length(vec), cardinality = length(rows))
    path <- dv_table(dv)
    log <- new.env()
    local_azure_fake(azure_fake(dirname(path), log))
    tbl <- lake_open(fake_uri(basename(path)), credentials = function() "tok")
    expect_error(lake_deletion_vectors(tbl), class = "zulake_error_uri", label = p)
    expect_error(lake_read(tbl), class = "zulake_error_uri", label = p)
    # Read from local disk, the same table applies the vector.
    expect_identical(lake_deletion_vectors(lake_open(path))$rows[[1L]], rows)
  }
})

test_that("NUL and invalid UTF-8 in List Blobs answers are classed errors (#49)", {
  head <- "<?xml version=\"1.0\" encoding=\"utf-8\"?><EnumerationResults><Blobs>"
  blob <- function(name, encoded = TRUE) {
    paste0(if (encoded) "<Blob><Name Encoded=\"true\">" else "<Blob><Name>", name, "</Name><Properties>",
           "<Last-Modified>Mon, 01 Jan 2024 00:00:00 GMT</Last-Modified><Content-Length>1</Content-Length>",
           "</Properties></Blob>")
  }
  tail <- "</Blobs><NextMarker /></EnumerationResults>"
  for (name in c("t/a%00b", "t/a%C3%28b", "t/a%FFb")) {
    expect_error(parse_blob_list(charToRaw(paste0(head, blob(name), tail)), "p"), class = "zulake_error_storage",
                 label = name)
  }
  with_nul <- c(charToRaw(paste0(head, blob("t/a", FALSE))), as.raw(0), charToRaw(tail))
  expect_error(parse_blob_list(with_nul, "p"), class = "zulake_error_storage")
  utf16 <- iconv(paste0(head, blob("t/a", FALSE), tail), "UTF-8", "UTF-16LE", toRaw = TRUE)[[1L]]
  expect_error(parse_blob_list(utf16, "p"), class = "zulake_error_storage")
  expect_identical(parse_blob_list(charToRaw(paste0(head, blob("t/a%C3%A9"), tail)), "p")$blobs$name, "t/aé")
})

test_that("the shipped cassettes are in serialization version 2, which R CMD build does not warn about (#37, #65)", {
  # R-devel's R CMD build announces "Added dependency on R >= 3.5.0" for any
  # file in version 3, whatever Depends says (tools/R/build.R computes
  # hasDep350 and no longer consults it); version 2 files raise nothing.
  shipped <- list.files(cassette_dir(), pattern = "[.]rds$", full.names = TRUE)
  expect_gte(length(shipped), length(cassette_tables))
  for (f in shipped) expect_identical(rds_version(f), 2L, label = basename(f))
  # The helpers themselves: a version 3 file is seen as one, and the
  # conversion keeps the interactions.
  dir <- withr::local_tempdir()
  f <- file.path(dir, "x.rds")
  x <- list(a = 1:10, b = "café")
  saveRDS(x, f, compress = FALSE)
  expect_identical(rds_version(f), 3L)
  cassettes_to_version2(dir)
  expect_identical(rds_version(f), 2L)
  expect_identical(readRDS(f), x)
  saveRDS(x, f, version = 3L)
  expect_identical(rds_version(f), 3L)
})

test_that("a size from Azure is a whole number of bytes up to 2^53 - 1, or a storage error (#68)", {
  listing <- function(size) charToRaw(paste0(
    "<EnumerationResults><Blobs><Blob><Name>a</Name><Properties><Content-Length>", size,
    "</Content-Length><Last-Modified>Mon, 01 Jan 2024 00:00:00 GMT</Last-Modified></Properties></Blob></Blobs>",
    "</EnumerationResults>"
  ))
  good <- c("0" = 0, "12" = 12, "007" = 7, "9007199254740990" = 2^53 - 2, "9007199254740991" = 2^53 - 1)
  bad <- c("Inf", "1e400", "12.5", "0x10", "1e3", " 12 ", "+1", "-1", "", "9007199254740992", "9007199254740993",
           "99999999999999999999")
  for (s in names(good)) expect_identical(parse_blob_list(listing(s), "p")$blobs$size, good[[s]], label = s)
  for (s in bad) expect_error(parse_blob_list(listing(s), "p"), class = "zulake_error_storage", label = s)
  # The same rule for head()'s Content-Length and a range's total.
  storage <- storage_for(fake_uri("zl-basic"), function() "tok")
  for (s in names(good)) {
    local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
      zuhttp::zu_response(200L, c(`Content-Length` = s, `Last-Modified` = "Thu, 26 Nov 2026 16:04:00 GMT"))
    }))
    expect_identical(storage$head("x")$size, good[[s]], label = s)
    expect_identical(content_range_total(paste0("bytes 0-0/", s)), good[[s]], label = s)
  }
  for (s in setdiff(bad, "")) {
    local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
      zuhttp::zu_response(200L, c(`Content-Length` = s, `Last-Modified` = "Thu, 26 Nov 2026 16:04:00 GMT"))
    }))
    expect_error(storage$head("x"), class = "zulake_error_storage", label = s)
    expect_identical(content_range_total(paste0("bytes 0-0/", s)), NA_real_, label = s)
  }
})

test_that("on Azure, a relative log path with a \"..\" segment sends no request (#66)", {
  dir <- withr::local_tempdir()
  for (p in c("../zl-basic/x.parquet", "x/../../zl-basic/x.parquet")) {
    write_commit(file.path(dir, "esc"), 0, c(protocol_line(), metadata_line(), add_line(p)))
    log <- new.env()
    local_azure_fake(azure_fake(dir, log))
    tbl <- lake_open(fake_uri("esc"), credentials = function() "tok")
    log$requests <- list()
    expect_error(lake_read(tbl), class = "zulake_error_corrupt_log", label = p)
    expect_error(lake_count(tbl, footers = TRUE), class = "zulake_error_corrupt_log", label = p)
    expect_length(log$requests, 0L)
  }
})

test_that("the snapshots of one lake_open() download each file once, and keep no token (#72)", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  parquet_gets <- function() sum(vapply(log$requests, function(r) r$method == "GET" && endsWith(r$path, ".parquet"), NA))
  token <- "tok-cache-72"
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() token)
  first <- lake_read(tbl)
  n <- parquet_gets()
  expect_identical(n, nrow(tbl$files))
  # lake_load() derives snapshots that share the cache: the latest version
  # and an earlier one download nothing they share with it.
  log$requests <- list()
  expect_identical(lake_read(lake_load(tbl)), first)
  expect_identical(parquet_gets(), 0L)
  older <- lake_load(tbl, version = 0)
  expect_identical(older$downloads, tbl$downloads)
  log$requests <- list()
  lake_read(older)
  expect_identical(parquet_gets(), sum(!older$files$path %in% tbl$files$path))
  # The cache holds paths under tempdir() only, never the token.
  cached <- unlist(tbl$downloads$files, use.names = FALSE)
  expect_true(is.character(cached) && length(cached) >= n)
  expect_true(all(startsWith(cached, file.path(tempdir(), "zulake-cache"))))
  expect_identical(ls(tbl$downloads, all.names = TRUE), "files")
  expect_no_token(tbl$downloads, token, "the download cache")
  expect_no_token(tbl, token, "the snapshot after a read")
  # A copy that is not the log's size on disk is downloaded again, and so
  # is one outside this session's cache directory (a snapshot restored in
  # another session names that session's files).
  writeBin(as.raw(1:3), tbl$downloads$files[[1L]])
  log$requests <- list()
  expect_identical(lake_read(tbl), first)
  expect_identical(parquet_gets(), 1L)
  elsewhere <- withr::local_tempfile(fileext = ".parquet")
  file.copy(tbl$downloads$files[[1L]], elsewhere)
  tbl$downloads$files[[1L]] <- elsewhere
  log$requests <- list()
  expect_identical(lake_read(tbl), first)
  expect_identical(parquet_gets(), 1L)
})

test_that("another lake_open() of the same table downloads again, even with the identical credentials function (#72)", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  parquet_gets <- function() sum(vapply(log$requests, function(r) r$method == "GET" && endsWith(r$path, ".parquet"), NA))
  creds <- function() "tok"
  first <- lake_read(lake_open(fake_uri("zl-basic"), credentials = creds))
  n <- parquet_gets()
  expect_gt(n, 0L)
  # The same URI, then every form of it, the host in upper case and the
  # root percent-encoded.
  uris <- c(fake_uri("zl-basic"), fake_uri("zl-basic", "dfs"), fake_uri("zl-basic", "blob"),
            "abfss://lake@ACCT.dfs.core.windows.net/zl-basic", "https://acct.blob.core.windows.net/lake/zl%2Dbasic",
            paste0(fake_uri("zl-basic"), "/"))
  for (uri in uris) {
    log$requests <- list()
    expect_identical(lake_read(lake_open(uri, credentials = creds)), first, label = uri)
    expect_identical(parquet_gets(), n, label = uri)
  }
})

test_that("lake_open() calls with other credentials never serve each other's files (#72)", {
  log <- new.env()
  deny <- FALSE
  local_azure_fake(azure_fake(fake_root(), log, auth = function(h) if (deny) 401L))
  parquet_gets <- function() sum(vapply(log$requests, function(r) r$method == "GET" && endsWith(r$path, ".parquet"), NA))
  first <- lake_read(lake_open(fake_uri("zl-basic"), credentials = function() "tok"))
  n <- parquet_gets()
  log$requests <- list()
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() "tok-b")
  expect_identical(lake_read(tbl), first)
  expect_identical(parquet_gets(), n)
  # A refusal is an error, never the files another snapshot fetched.
  deny <- TRUE
  for (other in list(function() "other", NULL)) {
    expect_error(lake_open(fake_uri("zl-basic"), credentials = other), class = "zulake_error_auth")
  }
  denied <- local({
    deny <<- FALSE
    on.exit(deny <<- TRUE)
    lake_open(fake_uri("zl-basic"), credentials = function() "third")
  })
  expect_error(lake_read(denied), class = "zulake_error_auth")
  expect_length(denied$downloads$files, 0L)
})

test_that("a download that fails while it is written leaves no file in the cache (#72)", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() "tok")
  dir <- file.path(tempdir(), "zulake-cache")
  before <- list.files(dir)
  local({
    write <- base::writeBin
    local_mocked_bindings(writeBin = function(object, con, ...) {
      write(object[seq_len(length(object) %/% 2L)], con)
      stop("disk full")
    }, .package = "base")
    expect_error(lake_read(tbl), "disk full")
  })
  expect_identical(list.files(dir), before)
  expect_length(tbl$downloads$files, 0L)
  expect_identical(nrow(lake_read(tbl)), 3L)
})

test_that("a log file cut short in transfer is refused before replay, whatever its kind (#122)", {
  # Each body ends early, without Content-Length; List Blobs (or the
  # sidecar action) gave the whole size. On main, zl-basic with commit 2 cut
  # opened with 6 rows instead of 3.
  log_name <- function(table, pattern, dir = fixture_table(table)) {
    f <- list.files(file.path(dir, "_delta_log"), pattern = pattern, recursive = TRUE)
    stopifnot(length(f) == 1L)
    paste0("_delta_log/", f)
  }
  # A copy of `table` without the log files matching `drop`, so that replay
  # needs the cut file.
  copy_without <- function(table, drop) {
    path <- local_fixture_copy(table, env = parent.frame())
    log <- file.path(path, "_delta_log")
    unlink(file.path(log, grep(drop, list.files(log), value = TRUE)))
    path
  }
  cases <- list(
    commit = list(path = fixture_table("zl-basic"), file = "_delta_log/00000000000000000002.json"),
    last_checkpoint = list(path = fixture_table("zl-checkpoint"), file = "_delta_log/_last_checkpoint"),
    compaction = list(
      path = copy_without("zl-log-compaction", "^00000000000000000002[.]json$"),
      file = "_delta_log/00000000000000000001.00000000000000000003.compacted.json"
    ),
    classic_checkpoint = list(
      path = copy_without("zl-checkpoint", "^0000000000000000000[0-9][.]|^00000000000000000005[.]checkpoint"),
      file = "_delta_log/00000000000000000010.checkpoint.parquet", checkpoint = 10
    ),
    multi_part_checkpoint = list(
      path = copy_without("zl-multipart-checkpoint", "^0000000000000000000[0-3][.]json$"),
      file = log_name("zl-multipart-checkpoint", "^00000000000000000004[.]checkpoint[.]0000000002[.]"), checkpoint = 4
    ),
    v2_checkpoint = list(
      path = copy_without("checkpoint-v2-table", "^0000000000000000000[0-7][.]json$|^00000000000000000006[.]checkpoint"),
      file = log_name("checkpoint-v2-table", "^00000000000000000008[.]checkpoint[.].*[.]json$"), checkpoint = 8
    ),
    sidecar = list(
      path = copy_without("checkpoint-v2-table", "^0000000000000000000[0-7][.]json$|^00000000000000000006[.]checkpoint"),
      file = log_name("checkpoint-v2-table", "^00000000000000000008[.]checkpoint[.].*[.]parquet$"), checkpoint = 8
    )
  )
  for (kind in names(cases)) {
    case <- cases[[kind]]
    root <- dirname(case$path)
    table <- basename(case$path)
    size <- file.size(file.path(case$path, case$file))
    local_azure_fake(azure_fake(root, new.env(), override = cut_blob(root, paste0(table, "/", case$file))))
    tbl <- "untouched"
    err <- tryCatch(tbl <- lake_open(fake_uri(table)), error = identity)
    expect_identical(tbl, "untouched", label = kind)
    if (is.null(case$checkpoint)) {
      expect_s3_class(err, "zulake_error_storage")
    } else {
      expect_s3_class(err, "zulake_error_checkpoint_unreadable")
      expect_identical(err$checkpoint, case$checkpoint, label = kind)
    }
    cause <- cause_of_class(err, "zulake_error_storage")
    expect_false(is.null(cause), label = kind)
    expect_identical(cause$path, case$file, label = kind)
    expect_identical(cause$listed_size, size, label = kind)
    expect_true(cause$size < size, label = kind)
    expect_match(conditionMessage(cause), sprintf("has %.0f bytes, but", cause$size), fixed = TRUE, label = kind)
  }
  # A version that does not read the cut commit opens, and a cut
  # compaction file is passed over while its commits are all in the log.
  local_azure_fake(azure_fake(fake_root(), new.env(), override = cut_blob(fake_root(), "zl-basic/_delta_log/00000000000000000002.json")))
  expect_oracle(replay_files_frame(lake_open(fake_uri("zl-basic"), version = 1), "path"), "zl-basic", 1, "add_actions")
  cut <- cut_blob(fake_root(), "zl-log-compaction/_delta_log/00000000000000000001.00000000000000000003.compacted.json")
  local_azure_fake(azure_fake(fake_root(), new.env(), override = cut))
  expect_oracle(replay_files_frame(lake_open(fake_uri("zl-log-compaction")), "path"), "zl-log-compaction", 5, "add_actions")
})

test_that("a local log file whose size differs from the listing's is refused (#122)", {
  # The listing and the read are two looks at the disk; a file changed
  # between them is refused, as on Azure. A Parquet checkpoint is read
  # through its local path, checked the same way.
  for (case in list(
    list(table = "zl-basic", file = "00000000000000000002.json", class = "zulake_error_storage"),
    list(table = "zl-checkpoint-no-last", file = "00000000000000000002.checkpoint.parquet", class = "zulake_error_storage")
  )) {
    path <- local_fixture_copy(case$table)
    if (endsWith(case$file, ".parquet")) {
      unlink(file.path(path, "_delta_log", sprintf("%020d.json", 0:1)))
    }
    storage <- storage_local(path)
    local <- storage
    storage$list <- function(prefix, after = NULL) {
      x <- local$list(prefix, after)
      x$size[x$name == case$file] <- x$size[x$name == case$file] + 1
      x
    }
    err <- tryCatch(snapshot_build(storage, path), error = identity)
    cause <- cause_of_class(err, case$class)
    expect_false(is.null(cause), label = case$file)
    expect_identical(cause$path, paste0("_delta_log/", case$file))
    want <- file.size(file.path(path, "_delta_log", case$file))
    expect_identical(c(cause$size, cause$listed_size), c(want, want + 1))
  }
})

test_that("a listing that names a blob twice is a storage error, on any page (#124, #123)", {
  table <- "zl-basic"
  files <- sort(list.files(file.path(fake_root(), table, "_delta_log")))
  listing <- function(names) {
    blobs <- vapply(names, function(f) {
      sprintf(
        paste0("<Blob><Name>%s/_delta_log/%s</Name><Properties><Last-Modified>Thu, 26 Nov 2026 16:04:00 GMT",
               "</Last-Modified><Content-Length>%s</Content-Length></Properties></Blob>"),
        table, f, format(file.size(file.path(fake_root(), table, "_delta_log", f)), scientific = FALSE)
      )
    }, "")
    zuhttp::zu_response(200L, body = charToRaw(paste0(
      "<EnumerationResults><Blobs>", paste(blobs, collapse = ""), "</Blobs><NextMarker /></EnumerationResults>"
    )))
  }
  # The latest commit twice gave a base R error; an earlier one, a version
  # listed twice by lake_log() and lake_history().
  for (dup in c(files[length(files)], files[1L])) {
    local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
      if (identical(r$query$comp, "list")) listing(sort(c(files, dup)))
    }))
    err <- tryCatch(lake_open(fake_uri(table), credentials = function() "tok"), error = identity)
    expect_s3_class(err, "zulake_error_storage")
    expect_match(conditionMessage(err), "twice", fixed = TRUE)
    expect_identical(err$path, paste0("_delta_log/", dup))
  }
  # Across pages too: the fake's second page repeats the first's last name.
  pages <- function(r) {
    if (!identical(r$query$comp, "list")) return(NULL)
    first <- is.null(r$query$marker)
    names <- if (first) files[1:2] else files[2:length(files)]
    resp <- listing(names)
    body <- rawToChar(resp$body)
    if (first) body <- sub("<NextMarker />", "<NextMarker>m</NextMarker>", body, fixed = TRUE)
    zuhttp::zu_response(200L, body = charToRaw(body))
  }
  local_azure_fake(azure_fake(fake_root(), new.env(), override = pages))
  expect_error(lake_open(fake_uri(table), credentials = function() "tok"), class = "zulake_error_storage")
})

test_that("a deletion vector whose HEAD is 404 is no such file, not a corrupt log (#123)", {
  skip_if_not_installed("zuroar")
  local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
    if (r$method == "HEAD" && grepl("deletion_vector_", r$path)) zuhttp::zu_response(404L, c(`x-ms-error-code` = "BlobNotFound"))
  }))
  tbl <- lake_open(fake_uri("table-with-dv-small"), credentials = function() "tok")
  err <- tryCatch(lake_read(tbl), error = identity)
  expect_s3_class(err, "zulake_error_storage")
  expect_match(conditionMessage(err), "no such file", fixed = TRUE)
})

test_that("a listing follows at most 100 empty pages in a row (#125)", {
  # Pages with no blob and a new marker each, `empty` of them, then the log.
  for (empty in c(99L, 100L, 101L)) {
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log, max_requests = 200L, override = function(r) {
      if (!identical(r$query$comp, "list")) return(NULL)
      at <- if (is.null(r$query$marker)) 0L else as.integer(sub("^m", "", r$query$marker))
      if (at >= empty) {
        # The last page: the log, as the fake lists it on a first page.
        query <- r$query
        query$marker <- NULL
        return(fake_list(fake_root(), query, 1000L))
      }
      zuhttp::zu_response(200L, body = charToRaw(sprintf(
        "<EnumerationResults><Blobs /><NextMarker>m%d</NextMarker></EnumerationResults>", at + 1L
      )))
    }))
    storage <- storage_for(fake_uri("zl-basic"), function() "tok")
    lists <- function() sum(vapply(log$requests, function(r) identical(r$query$comp, "list"), NA))
    if (empty <= 100L) {
      listed <- storage$list("_delta_log/")
      expect_identical(listed$name, storage_local(fixture_table("zl-basic"))$list("_delta_log/")$name, label = empty)
      expect_identical(lists(), empty + 1L, label = empty)
    } else {
      err <- tryCatch(storage$list("_delta_log/"), error = identity)
      expect_s3_class(err, "zulake_error_storage")
      expect_identical(err$path, "_delta_log/")
      expect_match(conditionMessage(err), "100 empty pages", fixed = TRUE)
      expect_identical(lists(), 101L)
    }
  }
  # An empty last page, with no marker, is the end of a listing as before.
  local_azure_fake(azure_fake(fake_root(), new.env(), override = function(r) {
    if (identical(r$query$comp, "list")) {
      zuhttp::zu_response(200L, body = charToRaw("<EnumerationResults><Blobs /><NextMarker /></EnumerationResults>"))
    }
  }))
  expect_identical(nrow(storage_for(fake_uri("zl-basic"), function() "tok")$list("_delta_log/")), 0L)
})

test_that("URIs and tokens with a final newline, surrounding space, a bad escape or non-ASCII are refused (#126)", {
  local_azure_fake(zuhttp::zu_mock_transport(function(req) stop("no request may be sent")))
  uris <- c(
    # A final newline after the container or the account: `$` in PCRE
    # matched before it.
    "https://acct.blob.core.windows.net/lake\n/t", "https://acct.blob.core.windows.net/lake\n",
    "abfss://lake\n@acct.dfs.core.windows.net/t", "https://acct\n.blob.core.windows.net/lake/t",
    # White space around a URI, Azure's or a local path's.
    " https://acct.blob.core.windows.net/lake/t", "https://acct.blob.core.windows.net/lake/t ",
    "\tabfss://lake@acct.dfs.core.windows.net/t", "abfss://lake@acct.dfs.core.windows.net/t\n",
    paste0(fixture_table("zl-basic"), " "), paste0(" ", fixture_table("zl-basic")),
    # A "%" that is not followed by two hexadecimal digits.
    "https://acct.blob.core.windows.net/lake/a%zzb", "https://acct.blob.core.windows.net/lake/a%",
    "abfss://lake@acct.dfs.core.windows.net/a%4", "abfss://lake@acct.dfs.core.windows.net/t/%g0"
  )
  for (uri in uris) {
    expect_error(lake_open(uri), class = "zulake_error_uri", label = encodeString(uri))
    expect_error(lake_is_table(uri), class = "zulake_error_uri", label = encodeString(uri))
  }
  # The escape and white-space refusals do not repeat the URI.
  for (uri in c("https://acct.blob.core.windows.net/lake/SECRET%zz", " https://acct.blob.core.windows.net/lake/SECRET")) {
    e <- catch_error(lake_open(uri), "zulake_error_uri")
    expect_false(grepl("SECRET", conditionMessage(e), fixed = TRUE), label = uri)
  }
  # A token: visible ASCII only, and "Bearer" alone is no token.
  for (bad in c("Bearer", "bearer", "BEARER", "Bearer  ", "abc def", "café", "tok ", "Bearer café",
                "SECRETé")) {
    log <- new.env()
    local_azure_fake(azure_fake(fake_root(), log))
    e <- catch_error(lake_open(fake_uri("zl-basic"), credentials = function() bad), "zulake_error_auth")
    expect_length(log$requests, 0L)
    expect_false(grepl("SECRET", conditionMessage(e), fixed = TRUE))
  }
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  lake_open(fake_uri("zl-basic"), credentials = function() "Bearer a.b-c_d~e+f/g=")
  expect_identical(unique(vapply(log$requests, function(r) r$headers$authorization, "")), "Bearer a.b-c_d~e+f/g=")
})

test_that("a cached copy is used only from the cache directory itself, not one whose name starts like it (#126)", {
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  parquet_gets <- function() sum(vapply(log$requests, function(r) r$method == "GET" && endsWith(r$path, ".parquet"), NA))
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() "tok")
  first <- lake_read(tbl)
  evil <- paste0(file.path(tempdir(), "zulake-cache"), "-evil")
  dir.create(evil, showWarnings = FALSE)
  withr::defer(unlink(evil, recursive = TRUE))
  for (key in names(tbl$downloads$files)) {
    moved <- file.path(evil, basename(tbl$downloads$files[[key]]))
    file.copy(tbl$downloads$files[[key]], moved)
    tbl$downloads$files[[key]] <- moved
  }
  log$requests <- list()
  expect_identical(lake_read(tbl), first)
  expect_identical(parquet_gets(), nrow(tbl$files))
})

test_that("a redirect from the storage endpoint is a storage error, and nothing reaches its target (#127)", {
  for (status in c(301L, 302L, 307L, 308L)) {
    for (what in c("list", "commit", "data", "range", "head")) {
      log <- new.env()
      local_azure_fake(azure_fake(fake_root(), log, override = function(r) {
        if (startsWith(r$host, "127.0.0.1")) return(zuhttp::zu_response(200L, body = raw()))
        hit <- switch(what,
          list = identical(r$query$comp, "list"),
          commit = r$method == "GET" && endsWith(r$path, ".json"),
          data = r$method == "GET" && endsWith(r$path, ".parquet"),
          range = !is.null(r$headers$range),
          head = r$method == "HEAD"
        )
        if (isTRUE(hit)) {
          zuhttp::zu_response(status, c(Location = sprintf("https://127.0.0.1:18999/%s", r$path)))
        }
      }))
      storage <- storage_for(fake_uri("zl-basic"), function() "tok")
      file <- "part-00000-08a25d6d-31b9-4a28-aeb4-7dc9520ede42-c000.snappy.parquet"
      call <- switch(what,
        list = function() storage$list("_delta_log/"),
        commit = function() storage$get("_delta_log/00000000000000000000.json"),
        data = function() storage$get(file),
        range = function() storage$get_range(file, 0, 3),
        head = function() storage$head(file)
      )
      err <- tryCatch(call(), error = identity)
      label <- paste(status, what)
      expect_s3_class(err, "zulake_error_storage")
      expect_identical(err$status, status, label = label)
      expect_false(any(vapply(log$requests, function(r) startsWith(r$host, "127.0.0.1"), NA)), label = label)
    }
  }
  # A mock transport follows no redirect itself: what zuhttp is asked for
  # is what the native transport would do. Every request asks for none.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log))
  lake_read(lake_open(fake_uri("zl-basic"), credentials = function() "tok"))
  expect_true(length(log$requests) > 0L)
  expect_true(all(vapply(log$requests, function(r) identical(r$redirects, 0L), NA)))
  # Through lake_open() and lake_read() too.
  log <- new.env()
  local_azure_fake(azure_fake(fake_root(), log, override = function(r) {
    if (r$method == "GET" && endsWith(r$path, ".parquet")) {
      zuhttp::zu_response(307L, c(Location = "https://127.0.0.1:18999/elsewhere.parquet"))
    }
  }))
  tbl <- lake_open(fake_uri("zl-basic"), credentials = function() "tok")
  err <- tryCatch(lake_read(tbl), error = identity)
  expect_s3_class(err, "zulake_error_storage")
  expect_identical(err$status, 307L)
  expect_false(any(vapply(log$requests, function(r) startsWith(r$host, "127.0.0.1"), NA)))
})

test_that("a 307 to another port, from a loopback endpoint, reaches nothing there (#127)", {
  skip_on_cran()
  ports <- 18000L + sample.int(2000L, 2L)
  target <- local_loopback_server(ports[2L])
  skip_if(is.null(target), "cannot start a loopback server")
  endpoint <- local_loopback_server(ports[1L], redirect_to = ports[2L])
  skip_if(is.null(endpoint), "cannot start a loopback server")
  withr::local_options(zulake.azure_client = NULL, zulake.azure_endpoint = sprintf("http://127.0.0.1:%d/acct", ports[1L]))
  err <- tryCatch(lake_open("abfss://lake@acct.dfs.core.windows.net/t", credentials = function() "tok"), error = identity)
  expect_s3_class(err, "zulake_error_storage")
  expect_identical(err$status, 307L)
  expect_match(readLines(endpoint), "^GET /acct/lake[?]")
  expect_length(readLines(target), 0L)
})
