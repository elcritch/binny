import bumpy
import ./native_dynlib_imported_reference as shared

type ParserConfig* = shared.SharedConfig

proc identityRect*(value: Rect): Rect {.noinline.} =
  value

proc identityConfig*(value: ParserConfig): ParserConfig {.noinline.} =
  value
