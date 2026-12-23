if status is-interactive
    fish_add_path ~/.local/bin
    mise activate fish | source
    carapace bun fish | source
end
