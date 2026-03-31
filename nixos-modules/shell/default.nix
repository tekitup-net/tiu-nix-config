{ ... }:
{
  programs.bash.interactiveShellInit = ''
    HISTCONTROL=ignoredups:erasedups
  '';
}
