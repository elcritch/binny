## As merenda's animations.nim: an opaque base with public subclasses and a
## generic value animation exported through a named specialization.
import agents, stylevalues

type
  ModifierKey* {.size: 1.} = enum
    shift
    system
    system_Binny
    binny_Runtime
    binny_Import0
    routines0

  AnimationBase* = ref object of DynamicAgent
    xDuration*: float
    running: bool

  Animation* = AnimationBase

  ValueAnimation*[T] = ref object of Animation
    startValue*, endValue*: T

  FloatAnimation* = ValueAnimation[float32]
    ## Generic types are selected through named specializations.

  PauseAnimation* = ref object of Animation
    ## Public, not configured: inferred from its opaque base.

  TimedAnimation = ref object of Animation
  DelayedAnimation* = ref object of TimedAnimation
  UnusedAnimation* = ref object of Animation

proc newPauseAnimation*(duration = defaultDuration()): PauseAnimation =
  PauseAnimation(xDuration: duration)

proc newDelayedAnimation*(): Animation =
  DelayedAnimation(xDuration: 1.0)

proc newValueAnimation*[T](startValue, endValue: T): ValueAnimation[T] =
  ValueAnimation[T](startValue: startValue, endValue: endValue, xDuration: 0.25)

proc fadeTo*(alpha: float32): FloatAnimation =
  newValueAnimation(1'f32, alpha)

proc start*(animation: Animation) =
  animation.running = true

proc isRunning*(animation: Animation): bool =
  animation.running

proc isPause*(animation: Animation): bool =
  animation of PauseAnimation

proc zeroOf*[T](kind: typedesc[T]): T =
  default(T)

proc zeroAlpha*(): float32 =
  zeroOf(float32)

proc modifierKey*(animation: Animation, key = ModifierKey.system): ModifierKey =
  doAssert not animation.isNil
  key

proc chroma*(key: ModifierKey): ModifierKey =
  key

proc missingAnimation*(animation: Animation = nil): bool =
  animation.isNil

proc defaultSentinels*(limit = high(int), ceiling = Inf, floor = NegInf,
    missing = NaN, label = "system.NaN"): bool =
  limit == high(int) and ceiling == Inf and floor == NegInf and
    missing != missing and label == "system.NaN"
