######################################################
# @timeit, @timeit_debug, @timeit_all and @notimeit  #
######################################################

# All macro forms normalize to (to, label, ex):
#
#   @timeit label ex
#   @timeit to label ex
#   @timeit [to|label] function f() ... end   (label defaults to the function name)
#
# `to` and `label` may be arbitrary expressions evaluated at run time. The user
# expression is spliced into an enabled branch (wrapped in a raw
# `Expr(:tryfinally)` so timing is exception safe) and a disabled branch (a
# bare copy). Unlike surface `try` the wrapper introduces no scope block, so
# assignments, `return`, `break` and `continue` behave as in the unwrapped
# code. When `isenabled(to)` folds to a compile-time `false` the enabled branch
# is dead and the whole thing reduces to just the expression.

"""
    @timeit [to::TimerOutput] label codeblock
    @timeit [to::TimerOutput] [label] function ... end
    @timeit [to::TimerOutput] funccall(args...)

Time the code block or function body under `label`, accumulating into `to`
(the default timer if not given). Returns the value of the timed expression.

When the timed expression is a plain or qualified function call and no label is
given, the label is derived from the callee, so `@timeit to foo(x)` is shorthand
for `@timeit to "foo" foo(x)`.
"""
macro timeit(args...)
    return timer_expr(__source__, __module__, false, args...)
end

"""
    @timeit_debug [to::TimerOutput] label codeblock

Like [`@timeit`](@ref), but compiled away unless debug timings are enabled for
the enclosing module with `TimerOutputs.enable_debug_timings(mod)`.
"""
macro timeit_debug(args...)
    # `invokelatest`: on Julia 1.12+ `isdefined` only sees bindings from the
    # world age the expansion started in, so a second `@timeit_debug` in the
    # same top-level expression would not see the definition below and would
    # define `timeit_debug_enabled` again.
    if !Base.invokelatest(isdefined, __module__, :timeit_debug_enabled)
        Core.eval(__module__, :(timeit_debug_enabled() = false))
    end
    return timer_expr(__source__, __module__, true, args...)
end

"""
    TimerOutputs.enable_debug_timings(m::Module; recursive::Bool = true)

Enable `@timeit_debug` sections in module `m`. With `recursive = true` (the
default) this also enables them in every submodule of `m`, so instrumenting a
whole package takes a single call on its top module. Pass `recursive = false`
to affect only `m` itself.
"""
enable_debug_timings(m::Module; recursive::Bool = true) = set_debug_timings(m, true, recursive)

"""
    TimerOutputs.disable_debug_timings(m::Module; recursive::Bool = true)

Disable `@timeit_debug` sections in module `m` (and its submodules unless
`recursive = false`). The inverse of [`enable_debug_timings`](@ref).
"""
disable_debug_timings(m::Module; recursive::Bool = true) = set_debug_timings(m, false, recursive)

function set_debug_timings(m::Module, value::Bool, recursive::Bool, seen::Base.IdSet{Module} = Base.IdSet{Module}())
    m in seen && return nothing
    push!(seen, m)
    # only modules that actually use `@timeit_debug` define this switch; skip
    # the rest so recursion over a package doesn't error on plain submodules
    if isdefined(m, :timeit_debug_enabled) && getfield(m, :timeit_debug_enabled)() != value
        Core.eval(m, :(timeit_debug_enabled() = $value))
    end
    if recursive
        for name in names(m; all = true)
            isdefined(m, name) || continue
            sub = getfield(m, name)
            # descend only into genuine child submodules (not `m` itself, its
            # parent, or `using`-imported modules), guarding against cycles
            if sub isa Module && sub !== m && parentmodule(sub) === m
                set_debug_timings(sub, value, recursive, seen)
            end
        end
    end
    return nothing
end

const TIMEIT_USAGE = "invalid macro usage for @timeit, use as @timeit [to] label codeblock"

default_timer_expr() = :($(TimerOutputs).DEFAULT_TIMER)

timer_expr(::LineNumberNode, ::Module, ::Bool, args...) = throw(ArgumentError(TIMEIT_USAGE))

# one macro argument: a function definition, or `@timeit foo(args)` timing a
# call under a label derived from the callee (#159)
function timer_expr(source::LineNumberNode, mod::Module, is_debug::Bool, ex)
    is_func_def(ex) && return timed_function_expr(source, mod, is_debug, default_timer_expr(), nothing, ex)
    label = call_label(ex)
    label === nothing && throw(ArgumentError(TIMEIT_USAGE))
    return timed_block_expr(source, mod, is_debug, default_timer_expr(), label, ex)
end

# two macro arguments: (label, ex), or for function definitions (to, funcdef)
# unless the first argument is a literal label, or `@timeit to foo(args)` timing
# a call on `to` under a label derived from the callee (#159)
function timer_expr(source::LineNumberNode, mod::Module, is_debug::Bool, to_or_label, ex)
    if is_func_def(ex)
        if to_or_label isa String
            return timed_function_expr(source, mod, is_debug, default_timer_expr(), to_or_label, ex)
        else
            return timed_function_expr(source, mod, is_debug, to_or_label, nothing, ex)
        end
    end
    # A nonliteral first argument may evaluate to either a timer or a label.
    # Resolve it once at run time, inside the debug gate when applicable.
    if !is_label_expr(to_or_label)
        label = call_label(ex)
        if label !== nothing
            @gensym resolved
            to = :(($resolved = $(call_timer_label)($to_or_label, $label))[1])
            return timed_block_expr(source, mod, is_debug, to, :($resolved[2]), ex)
        end
    end
    return timed_block_expr(source, mod, is_debug, default_timer_expr(), to_or_label, ex)
end

call_timer_label(to, label::String) = (to, label)
call_timer_label(label::String, ::String) = (DEFAULT_TIMER, label)

# three macro arguments: (to, label, ex)
function timer_expr(source::LineNumberNode, mod::Module, is_debug::Bool, to, label, ex)
    if is_func_def(ex)
        return timed_function_expr(source, mod, is_debug, to, label, ex)
    end
    return timed_block_expr(source, mod, is_debug, to, label, ex)
end

function is_func_def(ex)
    return ex isa Expr && (ex.head === :function || Base.is_short_function_def(ex))
end

# a literal or string-interpolation label (`"foo"`, `"foo_$i"`)
is_label_expr(x) = x isa String || (x isa Expr && x.head === :string)

# The label #159 derives from a timed call: the callee spelled as written, for a
# plain (`foo(args)` -> "foo") or qualified (`Mod.foo(args)` -> "Mod.foo") call.
# Operators, broadcasts, constructors with type parameters, indexing, etc. return
# `nothing`, so those still require an explicit label.
function call_label(ex)
    (ex isa Expr && ex.head === :call && !isempty(ex.args)) || return nothing
    return callee_name(ex.args[1])
end

function callee_name(callee)
    if callee isa Symbol
        return Base.isidentifier(callee) ? string(callee) : nothing
    elseif callee isa Expr && callee.head === :. && length(callee.args) == 2 && callee.args[2] isa QuoteNode
        left = callee_name(callee.args[1])
        right = callee.args[2].value
        (left === nothing || !(right isa Symbol) || !Base.isidentifier(right)) && return nothing
        return string(left, ".", right)
    end
    return nothing
end

# The full timed expression: run `ex` under section `label` of timer `to`,
# accumulating into a try/finally so it is exception safe, and evaluating to
# the value of `ex`. All functions are interpolated as objects so this works in
# any module.
#
# `ex` is spliced verbatim into both an enabled (timed) branch and a disabled
# branch. When `isenabled(to)` folds to a compile-time `false` — a
# `NoTimerOutput`, or a debug-disabled `@timeit_debug` — the enabled branch is
# dead and the whole thing reduces to a bare `ex` with no try/finally. That
# keeps `NoTimerOutput` genuinely zero-overhead, including on Julia 1.10 which
# does not elide an empty try/finally. Splicing `ex` verbatim (rather than
# behind a closure or temporary) also preserves its line numbers and lets
# `return`, `break`, `continue` and assignments behave as in the unwrapped code.
# Bodies that cannot be duplicated — a `@label`, a named function definition
# or a typed-local declaration, see `cannot_duplicate` — take the
# `single_copy_section` variant below.
function timed_section(to, label, ex, srcfile::Union{String, Nothing} = nothing, debug_mod::Union{Module, Nothing} = nothing; single_copy::Bool = false)
    @gensym to_local enabled data b₀ t₀ g₀
    # `@timeit_all` sections record the source file their label refers to
    push_call = srcfile === nothing ? :($(push!)($to_local, $label)) :
        :($(push_srcfile!)($to_local, $label, $srcfile))
    start = Any[
        :($data = $push_call),
        :($g₀ = $(gc_time)()),
        :($b₀ = $(gc_bytes)()),
        :($t₀ = $(time_ns)()),
    ]
    cleanup = quote
        $(do_accumulate!)($data, $t₀, $b₀, $g₀)
        $(pop!)($to_local)
    end
    if single_copy || cannot_duplicate(ex)
        return single_copy_section(debug_mod, to, ex, to_local, enabled, start, cleanup)
    end
    core = quote
        $to_local = $to
        $enabled = $(isenabled)($to_local)
        if $enabled
            $(start...)
            $(Expr(:tryfinally, ex, cleanup))
        else
            $ex
        end
    end
    debug_mod === nothing && return core
    return debug_gated(debug_mod, core, ex)
end

# Bodies that `cannot_duplicate` (#228, #234) get a single copy of `ex` with an
# unconditional try/finally, `enabled` deciding at run time whether to
# accumulate. Not the default because the
# try/finally then survives even when `isenabled(to)` folds to `false`, which
# costs a little on Julia 1.10.
function single_copy_section(debug_mod::Union{Module, Nothing}, to, ex, to_local, enabled, start::Vector{Any}, cleanup)
    init = quote
        $to_local = $to
        $enabled = $(isenabled)($to_local)
        if $enabled
            $(start...)
        end
    end
    if debug_mod !== nothing
        # keep `to` unevaluated when debug timings are off, as `debug_gated` does
        init = quote
            $enabled = false
            if $debug_mod.timeit_debug_enabled()
                $init
            end
        end
    end
    return quote
        $init
        $(
            Expr(
                :tryfinally, ex, quote
                    if $enabled
                        $cleanup
                    end
                end
            )
        )
    end
end

# gate `core` behind the per-module debug switch, falling back to a bare `ex`
# so a disabled `@timeit_debug` compiles away
function debug_gated(mod::Module, core, ex)
    return quote
        if $mod.timeit_debug_enabled()
            $core
        else
            $ex
        end
    end
end

# `@timeit to label ex` for code blocks. The whole expression is escaped so the
# user code (and its line numbers) survives verbatim into stacktraces and coverage.
function timed_block_expr(source::LineNumberNode, mod::Module, is_debug::Bool, to, label, ex)
    ex = macroexpand(mod, ex)
    return Expr(:block, source, esc(timed_section(to, label, ex, nothing, is_debug ? mod : nothing)))
end

# an (unescaped) expression that times `ex` and evaluates to its value
function timed_value_expr(mod::Module, is_debug::Bool, to, label, ex, srcfile::Union{String, Nothing} = nothing)
    return timed_section(to, label, ex, srcfile, is_debug ? mod : nothing)
end

# `@timeit [to] [label] function f() ... end`
function timed_function_expr(source::LineNumberNode, mod::Module, is_debug::Bool, to, label, ex)
    ex = macroexpand(mod, ex)
    def = splitdef(ex)
    if label === nothing
        # anonymous functions get a file:line label
        label = haskey(def, :name) ? string(def[:name]) : string(source.file, ":", source.line)
    end
    body = def[:body]
    wrapped = if is_debug
        @gensym inner
        # the closure lets the debug-disabled branch reduce to a plain call
        quote
            @inline function $inner()
                $body
            end
            $(timed_value_expr(mod, true, to, label, :($inner())))
        end
    else
        timed_value_expr(mod, false, to, label, body)
    end
    # remove line numbers of the wrapper code, but keep those of the user body
    # so stacktraces and coverage point into user code, and add the macro call
    # site at the top
    remove_linenums_keep!(wrapped, body)
    pushfirst!(wrapped.args, source)
    def[:body] = wrapped
    return esc(combinedef(def))
end

# Base.remove_linenums!, except the subtree `keep` is left untouched
function remove_linenums_keep!(ex, keep)
    if ex isa Expr && ex !== keep
        if ex.head === :block || ex.head === :quote
            filter!(x -> !(x isa LineNumberNode), ex.args)
        end
        for arg in ex.args
            remove_linenums_keep!(arg, keep)
        end
    end
    return ex
end

#############
# @notimeit #
#############

"""
    @notimeit [to] codeblock

Evaluate the code block with the timer disabled, restoring its previous state
afterwards.
"""
macro notimeit(args...)
    return notimeit_expr(args...)
end

notimeit_expr(args...) = throw(ArgumentError("invalid macro usage for @notimeit, use as @notimeit [to] codeblock"))

notimeit_expr(ex::Expr) = notimeit_expr(default_timer_expr(), ex)

function notimeit_expr(to, ex::Expr)
    return quote
        local to = $(esc(to))
        local enabled = $(isenabled)(to)
        $(disable_timer!)(to)
        local val
        $(
            Expr(
                :tryfinally,
                :(val = $(esc(ex))),
                quote
                    if enabled
                        $(enable_timer!)(to)
                    else
                        $(disable_timer!)(to)
                    end
                end
            )
        )
        val
    end
end

##################
# @timed_testset #
##################

"""
    @timed_testset [to::TimerOutput] "title" [options...] body

Run a `Test.@testset` while timing it under `title` in `to` (the default timer
if not given). A drop-in replacement for `@testset`: any options and the body
are forwarded verbatim, and nested `@timed_testset`s nest in the timer, so
`print_timer()` after the tests shows where test time went.

Requires `Test` to be loaded at the call site (it is not a dependency of
TimerOutputs); the emitted `@testset` is resolved there.

```julia
@timed_testset "trig" begin
    @timed_testset "sin" begin
        @test sin(0) == 0
    end
    @timed_testset "cos" begin
        @test cos(0) == 1
    end
end
```
"""
macro timed_testset(args...)
    return timed_testset_expr(__source__, __module__, args...)
end

const TIMED_TESTSET_USAGE = "invalid macro usage for @timed_testset, use as @timed_testset [to] \"title\" [options...] body"

function timed_testset_expr(source::LineNumberNode, mod::Module, args...)
    length(args) >= 2 || throw(ArgumentError(TIMED_TESTSET_USAGE))
    # a leading string is the title (default timer); otherwise it is the timer
    if is_label_expr(args[1])
        to, title, rest = default_timer_expr(), args[1], args[2:end]
    else
        length(args) >= 3 || throw(ArgumentError(TIMED_TESTSET_USAGE))
        to, title, rest = args[1], args[2], args[3:end]
    end
    # emit an unqualified `@testset` so it resolves in the caller's module; the
    # surrounding machinery escapes it. `title` labels the timer section and
    # names the testset.
    testset = Expr(:macrocall, Symbol("@testset"), source, title, rest...)
    return timed_block_expr(source, mod, false, to, title, testset)
end

###############
# @timeit_all #
###############

"""
    @timeit_all [to::TimerOutput] [label] codeblock
    @timeit_all [to::TimerOutput] [label] function ... end

Like [`@timeit`](@ref), but additionally times every statement, recursing into
`for`, `while`, `if`, `let` and `try` blocks and nested function definitions.
Statements are labeled `file:line: code`; when printed, the file is shown once
on the enclosing section (`name @ file`) and rows below it shorten to
`L<line>: code`. Wrap a statement in [`@notimeit`](@ref) to exclude it.
"""
macro timeit_all(args...)
    return timeit_all_expr(__source__, __module__, args...)
end

const TIMEIT_ALL_USAGE = "invalid macro usage for @timeit_all, use as @timeit_all [to] [label] codeblock"

timeit_all_expr(::LineNumberNode, ::Module, args...) = throw(ArgumentError(TIMEIT_ALL_USAGE))

function timeit_all_expr(source::LineNumberNode, mod::Module, ex)
    return timeit_all_expr(source, mod, default_timer_expr(), nothing, ex)
end

# a literal string is a label, anything else is the timer
function timeit_all_expr(source::LineNumberNode, mod::Module, to_or_label, ex)
    if to_or_label isa String
        return timeit_all_expr(source, mod, default_timer_expr(), to_or_label, ex)
    end
    return timeit_all_expr(source, mod, to_or_label, nothing, ex)
end

function timeit_all_expr(source::LineNumberNode, mod::Module, to, label, ex)
    ex isa Expr || throw(ArgumentError(TIMEIT_ALL_USAGE))
    if is_func_def(ex)
        return esc(instrument_function_def(source, mod, to, label, ex))
    end
    # bind the timer to a local once so every statement shares the same object,
    # even when `to` has side effects or is reassigned inside the block
    @gensym to_local
    instrumented = instrument(mod, to_local, ex, source)
    if label !== nothing
        instrumented = timed_section(to_local, label, instrumented, src_file(source); single_copy = true)
    end
    body = Expr(:block, :($to_local = $to), all_timer_body(to_local, ex, instrumented))
    return Expr(:block, source, esc(body))
end

# Keep an uninstrumented branch once, at the @timeit_all boundary. Its nested
# statements use single-copy wrappers to keep expansion linear, but Julia 1.10
# cannot eliminate their try/finally even for NoTimerOutput. Declarations that
# cannot be duplicated retain the same single-copy fallback as @timeit.
function all_timer_body(to, original, instrumented)
    cannot_duplicate(original) && return instrumented
    # Construct the wrapper without source locations, retaining the locations
    # of both user bodies for stacktraces and coverage.
    return Expr(:block, Expr(:if, :($to isa $(NoTimerOutput)), original, instrumented))
end

# Like `timed_function_expr` but with the body instrumented per statement, and
# unescaped so nested function definitions compose.
function instrument_function_def(source::LineNumberNode, mod::Module, to, label, ex::Expr)
    def = splitdef(ex)
    if label === nothing
        label = haskey(def, :name) ? string(def[:name]) : string(source.file, ":", source.line)
    end
    # bind the timer once per call so every statement shares the same object
    @gensym to_local
    original = def[:body]
    body = instrument(mod, to_local, original, source)
    timed = timed_section(to_local, label, body, src_file(source); single_copy = true)
    remove_linenums_keep!(timed, body)
    wrapped = all_timer_body(to_local, original, timed)
    pushfirst!(wrapped.args, :($to_local = $to))
    pushfirst!(wrapped.args, source)
    def[:body] = wrapped
    return combinedef(def)
end

function instrument(mod::Module, to, ex, line::LineNumberNode)
    if ex isa Expr && ex.head === :block
        return instrument_block(mod, to, ex, line)
    end
    return instrument_stmt(mod, to, ex, line)
end

function instrument_block(mod::Module, to, block::Expr, line::LineNumberNode)
    args = Any[]
    for arg in block.args
        if arg isa LineNumberNode
            line = arg
            push!(args, arg)
        else
            push!(args, instrument_stmt(mod, to, arg, line))
        end
    end
    return Expr(:block, args...)
end

# Statement heads spliced verbatim: control transfer may not move inside the
# `tryfinally`, and declarations/definitions must stay at their scope level.
# `return` is handled specially in `instrument_stmt`: its operand is timed while
# the transfer itself stays outside the wrapper.
const SKIPPED_STMT_HEADS = (
    :break, :continue, :symboliclabel, :symbolicgoto,
    :local, :global, :const, :import, :using, :export, :meta,
    :struct, :abstract, :primitive, :module, :macro, :toplevel,
)

# TimerOutputs' own macros manage their own sections
const SKIPPED_STMT_MACROS = (
    Symbol("@timeit"), Symbol("@timeit_debug"), Symbol("@timeit_all"), Symbol("@notimeit"),
)

function macro_name(ex::Expr)
    name = ex.args[1]
    if name isa Expr && name.head === :.
        name = name.args[end]
    end
    if name isa QuoteNode
        name = name.value
    end
    if name isa GlobalRef
        name = name.name
    end
    return name
end

# `ex` may not be spliced into both branches of `timed_section`: a duplicated
# `@label` is a syntax error (#228), a duplicated function definition
# defines the same method twice — for a named local function both copies lower
# to one closure type, which is method overwriting and fails precompilation
# (#234) — and a duplicated typed-local declaration (`x::T = 0`, `local x::T`,
# `x::T, y = t`) is a "multiple type declarations" syntax error (#241).
# Anonymous functions (`->`, `do`) are fine: each copy lowers to its own
# closure type — unless they capture a local assigned in `ex`, see
# `captures_assigned_local`. So is `::` in value position: an assertion, not a
# declaration.
cannot_duplicate(ex) = has_unduplicable_syntax(ex) || captures_assigned_local(ex)

function has_unduplicable_syntax(ex)
    ex isa Expr || return false
    ex.head === :symboliclabel && return true
    # Block/function forms expand macros before reaching this check. Macros
    # left by @timeit_all may still introduce declarations, so keep one copy.
    ex.head === :macrocall && return true
    is_func_def(ex) && return true
    ex.head === :(=) && declares_type(ex.args[1]) && return true
    ex.head === :local && any(declares_type, ex.args) && return true
    return any(has_unduplicable_syntax, ex.args)
end

# A local assigned in `ex` and captured by a closure in `ex` (`->`, `do`, a
# comprehension or generator) is assigned in both branches of a duplicated
# splice, so lowering boxes it (`Core.Box`), making the closure type unstable
# and not `isbits` (#248). A single copy assigns it once. The check is
# syntactic and errs towards matching (shadowing, keyword names, ...): a false
# positive only costs the try/finally of `single_copy_section`.
function captures_assigned_local(ex)
    ex isa Expr || return false
    assigned = Set{Symbol}()
    captured = Set{Symbol}()
    collect_captures!(assigned, captured, ex, false)
    return !isdisjoint(assigned, captured)
end

function collect_captures!(assigned::Set{Symbol}, captured::Set{Symbol}, ex, in_closure::Bool)
    if ex isa Symbol
        in_closure && push!(captured, ex)
        return
    end
    ex isa Expr || return
    head = ex.head
    # quoted code and globals are not locals of `ex`
    (head === :quote || head === :inert || head === :global) && return
    # assignments inside a closure bind the closure's own locals, or box an
    # outer local whether or not `ex` is duplicated
    if !in_closure
        if is_assignment_head(head)
            collect_lhs!(assigned, ex.args[1])
        elseif head === :local
            foreach(a -> collect_lhs!(assigned, a isa Expr && a.head === :(=) ? a.args[1] : a), ex.args)
        end
    end
    in_closure |= head === :-> || head === :generator
    for a in ex.args
        collect_captures!(assigned, captured, a, in_closure)
    end
    return
end

# `=` and updating assignments (`+=`, ...) rebind; broadcasting ones (`.=`,
# `.+=`) mutate in place
function is_assignment_head(head::Symbol)
    return Base.operator_precedence(head) == Base.prec_assignment && !startswith(String(head), '.')
end

# an assignment left-hand side that only binds variables (`x`, `x::T`, `(a, b)`,
# `(; a)`), as opposed to `a[i] = v` or `a.f = v` which call a function
function binds_locals(lhs)
    lhs isa Symbol && return true
    lhs isa Expr || return false
    lhs.head === :(::) && return length(lhs.args) == 2 && binds_locals(lhs.args[1])
    lhs.head === :... && return binds_locals(lhs.args[1])
    return lhs.head in (:tuple, :parameters) && all(binds_locals, lhs.args)
end

function collect_lhs!(assigned::Set{Symbol}, lhs)
    if lhs isa Symbol
        push!(assigned, lhs)
    elseif lhs isa Expr
        if lhs.head === :(::)
            # `x::T` declares `x`; a bare `::T` binds nothing
            length(lhs.args) == 2 && collect_lhs!(assigned, lhs.args[1])
        elseif lhs.head in (:tuple, :parameters, :...)
            foreach(a -> collect_lhs!(assigned, a), lhs.args)
        end
    end
    return
end

# `x::T` on an assignment left-hand side (possibly inside destructuring, e.g.
# `x::T, y = t` or `(; x::T) = s`) or under `local` declares the type of `x`
function declares_type(lhs)
    lhs isa Expr || return false
    lhs.head === :(::) && return length(lhs.args) == 2 && lhs.args[1] isa Symbol
    return lhs.head in (:tuple, :parameters, :...) && any(declares_type, lhs.args)
end

# Jumping across a `tryfinally` boundary is a lowering error, so a statement
# containing a goto or label is left uninstrumented.
function has_goto(ex)
    ex isa Expr || return false
    (ex.head === :symboliclabel || ex.head === :symbolicgoto) && return true
    if ex.head === :macrocall
        name = macro_name(ex)
        (name === Symbol("@goto") || name === Symbol("@label")) && return true
    end
    return any(has_goto, ex.args)
end

function instrument_stmt(mod::Module, to, ex, line::LineNumberNode)
    ex isa Expr || return ex
    head = ex.head
    head in SKIPPED_STMT_HEADS && return ex
    head === :macrocall && macro_name(ex) in SKIPPED_STMT_MACROS && return ex
    has_goto(ex) && return ex
    # `return e`: keep the control transfer verbatim but time its operand
    if head === :return
        if length(ex.args) == 1 && ex.args[1] isa Expr
            operand = instrument_inner(mod, to, ex.args[1], line)
            return Expr(:return, timed_section(to, stmt_label(ex, line), operand, src_file(line); single_copy = true))
        end
        return ex
    end
    head === :block && return instrument_block(mod, to, ex, line)
    is_func_def(ex) && return instrument_function_def(line, mod, to, nothing, ex)
    # `x = e`: time `e` but bind `x` outside the `tryfinally`. A local assigned
    # inside a try region and captured by a closure is boxed by lowering (#248).
    if head === :(=) && binds_locals(ex.args[1])
        rhs = timed_stmt_expr(to, stmt_label(ex, line), line, instrument_inner(mod, to, ex.args[2], line))
        return Expr(:(=), ex.args[1], rhs)
    end
    return timed_stmt_expr(to, stmt_label(ex, line), line, instrument_inner(mod, to, ex, line))
end

# recurse into the sub-blocks of control flow, leaving everything else alone
function instrument_inner(mod::Module, to, ex, line::LineNumberNode)
    ex isa Expr || return ex
    head = ex.head
    if head === :for || head === :while || head === :let
        return Expr(head, ex.args[1], instrument(mod, to, ex.args[2], line))
    elseif head === :if || head === :elseif
        args = copy(ex.args)
        for i in 2:length(args) # args[1] is the condition
            a = args[i]
            if a isa Expr && a.head === :elseif
                args[i] = instrument_inner(mod, to, a, line)
            elseif a isa Expr && a.head === :block
                args[i] = instrument_block(mod, to, a, line)
            end
        end
        return Expr(head, args...)
    elseif head === :try
        return Expr(:try, Any[a isa Expr && a.head === :block ? instrument_block(mod, to, a, line) : a for a in ex.args]...)
    elseif head === :block
        return instrument_block(mod, to, ex, line)
    elseif head === :(=) && !is_func_def(ex)
        return Expr(:(=), ex.args[1], instrument_inner(mod, to, ex.args[2], line))
    elseif head === :macrocall
        # `@inbounds for`, `@simd for`, `@views begin`, ... wrap control flow
        # whose body must still be instrumented. Recurse into the arguments,
        # leaving TimerOutputs' own macros (and `@notimeit`) untouched.
        macro_name(ex) in SKIPPED_STMT_MACROS && return ex
        return Expr(:macrocall, Any[a isa Expr ? instrument_inner(mod, to, a, line) : a for a in ex.args]...)
    end
    return ex
end

# One section around one statement. The statement's line number is restated
# inside the section so stacktraces point at user code, while the section's own
# bookkeeping code is stripped of line info.
function timed_stmt_expr(to, label::String, line::LineNumberNode, stmt)
    inner = Expr(:block, line, stmt)
    wrapped = timed_section(to, label, inner, src_file(line); single_copy = true)
    remove_linenums_keep!(wrapped, inner)
    return wrapped
end

const STMT_LABEL_WIDTH = 60

src_file(line::LineNumberNode) = basename(string(line.file))

function stmt_label(ex::Expr, line::LineNumberNode)
    prefix = string(src_file(line), ":", line.line, ": ")
    # Keep the whole `file:line:` prefix so distinct statements never collapse to
    # the same key (a long basename would otherwise truncate away line and code);
    # only the trailing code is shortened to fit the width.
    room = STMT_LABEL_WIDTH - textwidth(prefix)
    room <= 0 && return prefix
    return string(prefix, truncate_width(stmt_code(ex), room))
end

# a short single-line rendering of a statement for its section label; for
# control-flow constructs only the header is shown, not the (possibly huge) body
function stmt_code(ex::Expr)
    head = ex.head
    if head === :for
        return string("for ", stmt_string(ex.args[1]))
    elseif head === :while
        return string("while ", stmt_string(ex.args[1]))
    elseif head === :if
        return string("if ", stmt_string(ex.args[1]))
    elseif head === :let
        bindings = ex.args[1]
        if bindings isa Expr && bindings.head === :block && isempty(bindings.args)
            return "let"
        end
        return string("let ", stmt_string(bindings))
    elseif head === :try
        return "try"
    elseif head === :macrocall
        inner = ex.args[end]
        if inner isa Expr && inner.head in (:for, :while, :if, :let, :try)
            return string(stmt_string(ex.args[1]), " ", stmt_code(inner))
        end
    end
    return stmt_string(ex)
end

# single-line rendering of a statement for use in a section label
function stmt_string(ex)
    ex isa Expr || return string(ex)
    return join(split(string(strip_linenums!(copy(ex)))), " ")
end

# Base.remove_linenums!, but also blanks the line info of macro calls so they
# don't stringify as `#= file:line =#` comments
function strip_linenums!(ex::Expr)
    if ex.head === :macrocall && length(ex.args) >= 2 && ex.args[2] isa LineNumberNode
        ex.args[2] = nothing
    end
    if ex.head === :block || ex.head === :quote
        filter!(x -> !(x isa LineNumberNode), ex.args)
    end
    for arg in ex.args
        arg isa Expr && strip_linenums!(arg)
    end
    return ex
end

function truncate_width(str::String, maxwidth::Int)
    textwidth(str) <= maxwidth && return str
    width = 0
    for (i, c) in pairs(str)
        width += textwidth(c)
        if width > maxwidth - 1
            return string(str[1:prevind(str, i)], "…")
        end
    end
    return str
end
