# frozen_string_literal: true

require "dry/operation/errors"

module Dry
  class Operation
    module ClassContext
      # @api private
      class StepsMethodPrepender < Module
        FAILURE_HOOK_METHOD_NAME = :on_failure

        RESULT_HANDLER = lambda do |instance, method, result|
          return if result.success? ||
                    !(instance.methods + instance.private_methods).include?(
                      FAILURE_HOOK_METHOD_NAME
                    )

          failure_hook = instance.method(FAILURE_HOOK_METHOD_NAME)
          case failure_hook.arity
          when 1
            failure_hook.(result.failure)
          when 2
            failure_hook.(result.failure, method)
          else
            raise FailureHookArityError.new(hook: failure_hook)
          end
        end

        # Tracks which user-defined step method most recently returned a Failure
        # while a flow method is executing. Used to provide the second argument
        # to `#on_failure`.
        #
        # @api private
        class StepTracker
          def initialize(instance, flow_method)
            @instance = instance
            @flow_method = flow_method
            @user_owned = instance.class.ancestors - Dry::Operation.ancestors
            @inside_flow = false
            @depth = 0
            @failing_step = nil
          end

          attr_reader :failing_step

          def handle(tp)
            return unless tp.self.equal?(@instance)

            tp.event == :call ? handle_call(tp) : handle_return(tp)
          end

          private

          def handle_call(tp)
            if tp.method_id == @flow_method && !@inside_flow
              @inside_flow = true
              @depth = 0
            elsif @inside_flow
              @depth += 1
            end
          end

          def handle_return(tp)
            return unless @inside_flow

            if tp.method_id == @flow_method && @depth.zero?
              @inside_flow = false
              return
            end

            capture_if_failing_step(tp) if @depth == 1
            @depth -= 1
          end

          # A method called directly from the flow body sits at depth 1.
          # Capture its name if it returned a Failure — that's the step
          # whose result was about to be passed to `step`. Only consider
          # methods owned by the user's class so infrastructure helpers
          # (Failure, Success, step, steps) don't get attributed.
          def capture_if_failing_step(tp)
            return unless @user_owned.include?(tp.defined_class)
            return unless tp.return_value.is_a?(Dry::Monads::Result::Failure)

            @failing_step = tp.method_id
          end
        end

        def initialize(method:, result_handler: RESULT_HANDLER)
          super()
          @method = method
          @result_handler = result_handler
        end

        def included(klass)
          klass.prepend(mod)
        end

        private

        def mod
          @module ||= Module.new.tap do |mod|
            module_exec(@result_handler) do |result_handler|
              mod.define_method(@method) do |*args, **kwargs, &block|
                tracker = StepTracker.new(self, __method__)
                trace = TracePoint.new(:call, :return) { |tp| tracker.handle(tp) }

                result =
                  begin
                    trace.enable
                    steps { super(*args, **kwargs, &block) }
                  ensure
                    trace.disable
                  end

                step_name = (result.failure? && tracker.failing_step) || __method__
                result_handler.(self, step_name, result)
                result
              end
            end
          end
        end
      end
    end
  end
end
