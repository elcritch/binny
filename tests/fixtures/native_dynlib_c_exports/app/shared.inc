proc includedValue*(value: int): int {.inline.} = value + 37
proc includedValue*(value: string): string = value & "!"
