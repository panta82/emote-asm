# Building needs GNU as and ld through the gcc driver, Python with Pillow (raqm)
# and GdkPixbuf, librsvg's pixbuf loader, and the Noto Sans fonts.

VERSION ?= 0.1.0
NAME    := emote-asm-$(VERSION)-x86_64
STAGE   := build/stage
DIST    := build/dist
DOC     := $(STAGE)/usr/share/doc/emote-asm

build/emote-asm: emote.S build/assets.h
	gcc -nostdlib -static -no-pie -Wl,--build-id=none -Ibuild -Wa,-Ibuild -o $@ emote.S

build/assets.h: tools/build_assets.py $(wildcard static/*.csv static/fonts/*.ttf static/icons/hicolor/scalable/actions/*.svg)
	python3 tools/build_assets.py build

.PHONY: test install uninstall dist stage tarball deb rpm clean

test: build/emote-asm
	python3 tests/test_emote.py

install: tarball
	build/$(NAME)/install.sh

uninstall:
	packaging/install.sh --uninstall

# Everything a release contains. rpm needs rpmbuild, deb needs dpkg-deb.
dist: tarball deb rpm
	cd $(DIST) && sha256sum *.tar.gz *.deb *.rpm > SHA256SUMS

stage: build/emote-asm
	rm -rf $(STAGE)
	install -Dm755 build/emote-asm $(STAGE)/usr/bin/emote-asm
	strip $(STAGE)/usr/bin/emote-asm
	install -Dm644 emote-asm.service $(STAGE)/usr/lib/systemd/user/emote-asm.service
	install -Dm644 README.md $(DOC)/README.md
	install -Dm644 packaging/copyright $(DOC)/copyright
	install -Dm644 LICENSE.md $(DOC)/licenses/GPL-3.0.md
	install -Dm644 static/fonts/LICENSE $(DOC)/licenses/Noto-OFL-1.1.txt
	install -Dm644 static/icons/LICENSE $(DOC)/licenses/Lucide-ISC-MIT.txt

tarball: stage
	rm -rf build/$(NAME)
	mkdir -p build/$(NAME) $(DIST)
	cp -r $(STAGE)/usr/bin/emote-asm emote-asm.service packaging/install.sh $(DOC)/. build/$(NAME)
	tar -C build --owner=0 --group=0 -czf $(DIST)/$(NAME).tar.gz $(NAME)

deb: stage
	mkdir -p $(STAGE)/DEBIAN $(DIST)
	sed -e "s/@VERSION@/$(VERSION)/" -e "s/@SIZE@/$$(du -sk $(STAGE)/usr | cut -f1)/" \
		packaging/control > $(STAGE)/DEBIAN/control
	dpkg-deb --root-owner-group -Zxz --build $(STAGE) $(DIST)/emote-asm_$(VERSION)_amd64.deb
	rm -r $(STAGE)/DEBIAN

rpm: stage
	mkdir -p $(DIST)
	rpmbuild -bb --quiet --target x86_64 --define "_topdir $(CURDIR)/build/rpm" \
		--define "version $(VERSION)" --define "stage $(CURDIR)/$(STAGE)" packaging/emote-asm.spec
	cp build/rpm/RPMS/x86_64/*-$(VERSION)-*.rpm $(DIST)

clean:
	rm -rf build
