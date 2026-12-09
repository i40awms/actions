#!/usr/bin/env bash
# exit 0 se il branch può far partire il CD di infra. Duplicato in
# docker/scripts/validate-dispatch.sh (branch_allowed): le due liste vanno insieme,
# scripts/tests/validate-dispatch.test.sh le confronta.
set -euo pipefail

branch=${1:-}
[[ $branch =~ ^[A-Za-z0-9][A-Za-z0-9._/-]*$ && $branch != *..* && $branch != */ && $branch != *//* ]] || exit 1
case $branch in
  develop | main | eco | roadmap/* | sprint* | epic* | feature/*) exit 0 ;;
  *) exit 1 ;;
esac
