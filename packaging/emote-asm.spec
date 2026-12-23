%global debug_package %{nil}
%global __os_install_post %{nil}
%global _build_id_links none
%define _binary_payload w6.xzdio

Name:           emote-asm
Version:        %{version}
Release:        1
Summary:        Tiny emoji picker for X11, written in assembly
License:        GPL-3.0-or-later AND OFL-1.1 AND CC-BY-SA-4.0 AND ISC AND MIT
URL:            https://github.com/panta82/emote-asm

%description
Opens on a keyboard shortcut, searches emojis by name or tag, and pastes the
chosen ones into the app you were using. A static binary with no dependencies,
locked in memory so that it opens instantly even when the computer is swapping.

X11 only, it does not support Wayland. Start it for your user with
"systemctl --user enable --now emote-asm".

%install
mkdir -p %{buildroot}
cp -r %{stage}/usr %{buildroot}/

%files
%defattr(-,root,root,-)
/usr/bin/emote-asm
/usr/lib/systemd/user/emote-asm.service
%doc /usr/share/doc/emote-asm
