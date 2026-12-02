module Garnet::CLI
  # Environment variable naming the editor role profile `garnet edit`
  # chose (`--profile` or `editor.profile`). Unset when no profile applies.
  # The editor shows only that profile's modes and plugins.
  EDITOR_PROFILE_ENV = "GARNET_EDITOR_PROFILE"

  # Environment variable holding the path of a log the editor should show
  # when it starts: the compiler output of a failed editor rebuild, or a
  # report that the freshly built editor crashed at startup. Set only when
  # `garnet edit` fell back to the last good editor binary.
  EDITOR_BUILD_ERRORS_ENV = "GARNET_EDITOR_BUILD_ERRORS"

  # Exit status with which the editor asks `garnet edit` to rebuild it and
  # start it again with the same arguments and profile (EX_TEMPFAIL).
  EDITOR_RESTART_EXIT = 75

  # A named editor role profile from `editor.profiles` in
  # `garnet.project.json`: the editor modes (such as "scenes", "data",
  # "code" and "assets") and editor plugin ids it shows. An empty list
  # means all modes or all plugins.
  record EditorProfile, name : String, label : String?, modes : Array(String), plugins : Array(String) do
    # The label to show for this profile: `label`, or the name.
    def display_name : String
      label || name
    end

    # Whether this profile shows the mode *id*.
    def mode?(id : String) : Bool
      modes.empty? || modes.includes?(id)
    end

    # Whether this profile enables the editor plugin *id*.
    def plugin?(id : String) : Bool
      plugins.empty? || plugins.includes?(id)
    end
  end
end
