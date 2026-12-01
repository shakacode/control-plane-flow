# frozen_string_literal: true

# Runs a block as if the process had no UTF-8 locale (LANG and LC_ALL unset or "C"),
# where Ruby's default external encoding is US-ASCII.
module ExternalEncodingHelpers
  def with_external_encoding(encoding)
    original = Encoding.default_external
    silence_encoding_warning { Encoding.default_external = encoding }
    yield
  ensure
    silence_encoding_warning { Encoding.default_external = original }
  end

  private

  def silence_encoding_warning
    verbose = $VERBOSE
    $VERBOSE = nil
    yield
  ensure
    $VERBOSE = verbose
  end
end
