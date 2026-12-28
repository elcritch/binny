## Stops compilation with a Nim older than 2.4.4. `binny.nimble` declares the
## same requirement, but Atlas and plain `nim c` builds do not check it.
{.used.}

when (NimMajor, NimMinor, NimPatch) < (2, 4, 4):
  {.error: "Binny requires Nim 2.4.4 or later".}
