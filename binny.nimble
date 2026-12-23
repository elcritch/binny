version = "0.15.0"
author = "Jaremy Creechley"
description = "Build native Nim dynamic libraries and strongly typed bindings without C export shims"
license = "MIT"

requires "nim >= 2.4.4"

feature "reference":
  requires "libbacktrace"
  # requires "https://sourceware.org/git/binutils-gdb.git"
  # requires "https://github.com/gimli-rs/gimli.git"

feature "test":
  requires "bumpy >= 1.1.3"
  requires "chroma"
