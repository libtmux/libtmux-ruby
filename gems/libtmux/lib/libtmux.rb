# frozen_string_literal: true

require "libtmux/version"
require "libtmux/errors"
require "libtmux/interrupt_guard"
require "libtmux/server_ops"
require "libtmux/process"
require "libtmux/endpoint"
require "libtmux/metadata"
require "libtmux/selection"
require "libtmux/entity"
require "libtmux/server"
require "libtmux/support"
require "libtmux/operations"
require "libtmux/criteria"
require "libtmux/capture"
require "libtmux/source_query"
require "libtmux/control"
require "libtmux/group"
require "libtmux/owned"
require "libtmux/terminal"
require "libtmux/text_wait"
require "libtmux/program"

module LibTmux
  autoload :OptionCatalog, "libtmux/option_catalog"
end
