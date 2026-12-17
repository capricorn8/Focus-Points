-- No asynchronous work is needed to close the buffered logfile.
return {
  LrShutdownFunction = function(doneFunction)
    local Log = require 'Log'
    Log.close()
    doneFunction()
  end,
}
