import types

type ExternalHandle* = ptr object of ExternalBase
  token*: int
