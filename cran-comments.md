## Submission

This is a first submission.

## R CMD check results

0 errors | 0 warnings | 1 note

* This is a new release.

## Test environments

The checks run on GitHub Actions through the reusable workflows of
[pedrobtz/r-actions](https://github.com/pedrobtz/r-actions), each with
`R CMD check --as-cran`:

* macOS (latest), R release
* Windows (latest), R release and R-devel
* Ubuntu (latest), R release and R oldrel-1
* R-devel containers: GCC 16, clang 23 and Ubuntu clang
* R-hub `nosuggests` (only hard dependencies), which checks that a table
  needing the suggested 'zuroar' is refused with a classed error

## Method References

The package follows the Delta Lake protocol, cited in `Description` as
Armbrust et al. (2020) <doi:10.14778/3415478.3415560>. It implements no
other published method.

## Test data

`tests/testthat/fixtures/` holds Delta tables copied from the 'delta-rs'
project's tests (Apache License 2.0). Their copyright holders are listed in
`Authors@R`, and `inst/COPYRIGHTS` gives the details.
