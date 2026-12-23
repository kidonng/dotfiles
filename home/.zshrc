export PATH="$HOME/.local/bin:$PATH"
eval "$(mise activate zsh)"

autoload -U compinit && compinit
zstyle ':completion:*' format $'\e[2;37mCompleting %d\e[m'
source <(carapace bun zsh)
