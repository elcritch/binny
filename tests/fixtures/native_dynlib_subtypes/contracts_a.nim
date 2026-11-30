import binny/native_dynlib/declarations

type
  ContractPart* = object
    number*: int
  ContractPayload* = object
    part*: ContractPart
  PrivatePayload* = object
    hidden*: int
  ContractLevel* = int8
  NativeTextStorage* = ref object
    text: string
  ContractAttributedString* = NativeTextStorage
  PrivateKind = enum
    pkFirst, pkSecond

let
  parentContract* = "parent"
  contract* = "first"
  exceptedContract* = "excepted"
  skippedContract* = "skipped"
  scopedContract* = "scoped"
  privateContract = "private"

registerPublicNativeNim(parentContract):
  template parentDescription*(): int = 17

registerPublicNativeNim(contract, parentContract, seq[ContractPayload], ContractLevel,
    ContractAttributedString, PrivateKind):
  template projectedContract*(): int =
    ContractPayload(part: ContractPart(number: 25)).part.number + parentDescription()
  template projectedLevel*(value: ContractLevel): int = int(value)
  template projectedAttributed*(value: ContractAttributedString): int = sizeof(value)
  template projectedKind*(): int = ord(PrivateKind.pkSecond)

registerPublicNativeNim(exceptedContract):
  template projectedExcepted*(): int = 1

registerPublicNativeNim(skippedContract):
  template projectedSkipped*(): int = 2

registerPublicNativeNim(scopedContract):
  template projectedScoped*(): int = 3

registerPublicNativeNim(privateContract, PrivatePayload):
  template projectedPrivate*(): int = 4
