module Xev
  # :nodoc:
  # Code generators that keep the API data-driven: an operation is written
  # once on `Loop`, and watchers and `Runner` declare which ones they expose.
  #
  # - Including `Ops` adds, after the type is complete, an overload without
  #   the `c` argument for every public method that takes exactly one
  #   `Completion`, named `c`, and a block; it allocates the completion and
  #   returns it.
  # - `fd_op` defines a watcher method from a `Loop` operation, with the
  #   watcher's `@fd` in place of the `fd` argument.
  # - `await_op` defines a `Runner` method from a `Loop` operation that
  #   suspends the fiber and returns the `Result`. Its arguments go to the
  #   loop thread through a pointer to a named tuple on the fiber's stack,
  #   so the operation allocates no closure.
  #
  # The doc comment above an `fd_op` or `await_op` line documents the
  # generated methods. *having* selects the `Loop` overloads with an
  # argument of that name; other named arguments replace defaults.
  module Ops
    macro included
      macro finished
        \{% for m in @type.methods %}
          \{% completions = m.args.select { |a| a.restriction.stringify == "Completion" } %}
          \{% if m.visibility == :public && m.block_arg && completions.size == 1 && completions[0].name.stringify == "c" %}
            \{{ m.doc.empty? ? "".id : ("# " + m.doc.lines.join("\n# ") + "\n#\n# Allocates the completion and returns it.").id }}
            \{% rest = m.args.reject { |a| a.name.stringify == "c" } %}
            def \{{m.name}}(\{% for a in rest %}\{{a}}, \{% end %}&\{{m.block_arg.name}} : \{{m.block_arg.restriction}}) : Completion
              c = Completion.new
              \{{m.name}}(\{{m.args.map(&.internal_name).splat}}, &\{{m.block_arg.name}})
              c
            end
          \{% end %}
        \{% end %}
      end
    end

    # Defines watcher method *name* forwarding to `Loop#to` on `@fd`.
    macro fd_op(name, to = nil, having = nil, **defaults)
      {% to ||= name %}
      {% for m in ::Xev::Loop.methods.select { |op| op.name == to.id && op.block_arg && op.args.any? { |a| a.name.stringify == "fd" } && (having.nil? || op.args.any? { |a| a.name == having.id }) } %}
        def {{name.id}}(loop : Loop, {{m.args.reject { |a| a.name.stringify == "fd" }.map { |a| defaults[a.name.symbolize] ? "#{a.name} : #{a.restriction} = #{defaults[a.name.symbolize]}".id : a }.splat}}, &block : {{m.block_arg.restriction}}) : Nil
          loop.{{to.id}}({{m.args.map { |a| a.name.stringify == "fd" ? "@fd".id : a.internal_name }.splat}}, &block)
        end
      {% end %}
    end

    # Defines `Runner` method *name* awaiting `Loop#name`; arguments named in
    # *skip* keep their defaults.
    macro await_op(name, having = nil, skip = [] of Nil)
      {% skipped = skip.map(&.id.stringify) %}
      {% for m in ::Xev::Loop.methods.select { |op| op.name == name.id && op.block_arg && op.args.any? { |a| a.name.stringify == "c" } && (having.nil? || op.args.any? { |a| a.name == having.id }) } %}
        {% kept = m.args.reject { |a| a.name.stringify == "c" || skipped.includes?(a.name.stringify) } %}
        def {{name.id}}({{kept.splat}}) : Result
          xev_args = { {{kept.map { |a| "#{a.internal_name}: #{a.internal_name}".id }.splat}} }
          await(nil, pointerof(xev_args)) do |xev_loop, xev_c, xev_cb, xev_a|
            xev_loop.{{name.id}}({{m.args.map { |a| a.name.stringify == "c" ? "xev_c".id : (skipped.includes?(a.name.stringify) ? a.default_value : "xev_a.value[:#{a.internal_name}]".id) }.splat}}, &xev_cb)
          end
        end
      {% end %}
    end
  end
end
