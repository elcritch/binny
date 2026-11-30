## As merenda's markdownviews.nim: a private text view keeps private buttons in
## a table. No stand-in field reaches that view, so only its procs realize the
## `Table` instance.
import std/tables
import bumpy
import viewbase, buttons

type
  HeadingButton = ref object of Button
    heading: string

  MarkdownTextView = ref object of View
    headingButtons: Table[string, HeadingButton]

  MarkdownView* = ref object of View
    textView: View

proc newMarkdownView*(): MarkdownView =
  let textView = MarkdownTextView()
  textView.initViewFields(rect(0, 0, 100, 100), "markdown-text")
  textView.headingButtons["intro"] = HeadingButton(xTitle: "Intro", heading: "intro")
  result = MarkdownView(textView: textView)
  result.initViewFields(rect(0, 0, 100, 100), "markdown")
  result.addSubview(textView)

proc headingCount*(view: MarkdownView): int =
  MarkdownTextView(view.textView).headingButtons.len
