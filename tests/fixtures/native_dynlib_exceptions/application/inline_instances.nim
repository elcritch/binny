import inline_generics

# Instantiate only here, outside the selected generic declarations' module.
doAssert inlineDirect(10) == 11
doAssert inlineIncluded(10) == 12
