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
  groupedImports* = "grouped imports"
  selectiveImports* = "selective imports"
  conflictingAlias* = "conflicting alias"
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

registerPublicNativeNim(groupedImports):
  import std/[options, strutils as numbers]
  import std/sequtils as shardSeq except toSeq
  from std/times as shardClock import Duration
  from std/math as sharedAlias import floor
  template projectedGroupedImports*(): int =
    let delay: shardClock.Duration = Duration.default
    doAssert delay == Duration.default
    some(numbers.parseInt("18") + int(sharedAlias.floor(3.5))).get()

registerPublicNativeNim(selectiveImports):
  from std/options import some
  from std/strutils as numbers import parseInt
  from std/strutils as parseOnly import parseInt
  from std/times as shardClock import initDuration, inMilliseconds
  from std/math as sharedAlias import ceil
  static: doAssert not declared(DateTime)
  static: doAssert not declared(toSeq)
  template projectedSelectiveImports*(): int =
    some(numbers.parseInt("15") + parseOnly.parseInt("2")).get() +
      int(inMilliseconds(shardClock.initDuration(milliseconds = 5))) +
      int(sharedAlias.ceil(3.5))

registerPublicNativeNim(conflictingAlias):
  from std/strutils as sharedAlias import parseInt
  from std/sequtils as shardSeq import toSeq
  template projectedConflictingAlias*(): int = sharedAlias.parseInt("70") + toSeq(1 .. 3).len

registerPublicNativeNim(privateContract, PrivatePayload):
  template projectedPrivate*(): int = 4
