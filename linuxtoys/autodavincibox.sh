#!/bin/bash
source "$SCRIPT_DIR/libs/linuxtoys.lib"

# install dependencies
davinciboxdeps () {
    if is_debian || is_ubuntu; then
		if is_ubuntu; then
        	sudo_ add-apt-repository ppa:michel-slm/distrobox -y
        	apt_transaction sudo_ apt-get update
    	fi
        if is_rocm_capable && ! is_nvidia; then
			if is_debian; then
            	pkg_install --no-recommends rocm-podman-support
			else
				prep_tmp
				wget https://repo.radeon.com/rocm/rocm.gpg.key -O - | gpg --dearmor | sudo_ tee /etc/apt/keyrings/rocm.gpg > /dev/null
				_codename="$(. /etc/os-release && echo "$VERSION_CODENAME")"
				if [ "$_codename" != "noble" ]; then # change when rocm supports codename of resolute
					_codename="noble"
				fi
				echo "deb [arch=amd64 signed-by=/etc/apt/keyrings/rocm.gpg] https://repo.radeon.com/amd-container-toolkit/apt/ ${_codename} main" | sudo_ tee /etc/apt/sources.list.d/amd-container-toolkit.list
				apt_transaction sudo_ apt-get update
				if ! lsmod | grep amdgpu; then
					sudo_ modprobe amdgpu || fatal "Failed to load amdgpu kernel module."
				fi
				pkg_install amd-container-toolkit
			fi
		fi
    fi
	if is_nvidia; then
		if is_ubuntu || is_debian; then
			pkg_install ca-certificates curl gnupg
			curl -fsSL https://nvidia.github.io/libnvidia-container/gpgkey | sudo_ gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg \
  				&& curl -s -L https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list | \
    			sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' | \
    			sudo_ tee /etc/apt/sources.list.d/nvidia-container-toolkit.list
			apt_transaction sudo_ apt-get update
		elif is_fedora || is_ostree || is_rhel; then
			pkg_install curl
			curl -s -L -k https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo | \
  				sudo_ tee /etc/yum.repos.d/nvidia-container-toolkit.repo
		elif is_suse; then
			sudo_ zypper ar https://nvidia.github.io/libnvidia-container/stable/rpm/nvidia-container-toolkit.repo
		fi
        pkg_install nvidia-container-toolkit
		if ! is_arch && ! is_cachy; then
			pkg_install nvidia-container-toolkit-base libnvidia-container-tools libnvidia-container1
		else
			pkg_install libnvidia-container
		fi
		sleep 1
		summon_optimizers
		nvidia_ctkpatch
    fi
    local _container_deps=(podman lshw distrobox unzip)
    if [ -d /dev/vboxusb ]; then
        _container_deps+=(crun)
    fi
    pkg_install "${_container_deps[@]}"
    if is_nvidia; then
        dvbox_crun_wrapper
    fi
}

# podman 6.2.0 regression (podman issue #30233): its CDI library auto-adds a
# "ridmap" mount option to every CDI bind mount whenever the container spec
# carries a user namespace. Rootless containers cannot create idmapped mounts
# of files owned by the initial user namespace, so crun aborts the start with
# "mount_setattr `<path>`: Operation not permitted: OCI permission denied".
# This deploys a crun wrapper that strips the bogus option from the container
# spec before the runtime sees it. It is passed to podman with --runtime for
# the davincibox container only, so no other container on the host changes
# behavior, and it is a no-op with podman releases that do not inject the
# option (including the fixed ones).
dvbox_crun_wrapper () {
    local _wrapper="$HOME/.local/linuxtoys/bin/crun-noidmap"
    local _crun_path _body
    _crun_path=$(command -v crun 2>/dev/null) || fatal "crun is not available for the container runtime wrapper."
    _body=$(cat <<'EOF'
#!/usr/bin/env bash
# AutoResolveBox crun wrapper: podman 6.2.0's CDI library wrongly injects
# "ridmap" mount options into CDI bind mounts whenever the container spec
# carries a user namespace (podman issue #30233). Rootless containers cannot
# create idmapped mounts of files owned by the initial user namespace, so
# crun aborts at start with "mount_setattr ...: Operation not permitted".
# Stripping the options restores plain bind mounts. The wrapper is a no-op
# when the options are absent, and only affects the container that was
# created with it.
_crun_real="__CRUN_PATH__"
_bundle=""
_next=""
for _arg in "$@"; do
    if [[ -n "$_next" ]]; then
        _bundle="$_arg"
        _next=""
    fi
    case "$_arg" in
        --bundle) _next=1 ;;
        -b) _next=1 ;;
        --bundle=*) _bundle="${_arg#--bundle=}" ;;
    esac
done
if [[ -n "$_bundle" && -f "$_bundle/config.json" ]] &&
    grep -q -e '"idmap"' -e '"ridmap"' "$_bundle/config.json"; then
    # -z feeds the whole file as one record so options spanning lines
    # (pretty-printed specs) are matched too.
    sed -z -E \
        -e 's/"idmap"[[:space:]]*,[[:space:]]*//g' \
        -e 's/[[:space:]]*,[[:space:]]*"idmap"//g' \
        -e 's/"ridmap"[[:space:]]*,[[:space:]]*//g' \
        -e 's/[[:space:]]*,[[:space:]]*"ridmap"//g' \
        -e 's/"ridmap"//g' \
        -e 's/"idmap"//g' \
        -i "$_bundle/config.json"
fi
exec "$_crun_real" "$@"
EOF
) || fatal "Failed to build the crun wrapper."
    _body="${_body//__CRUN_PATH__/${_crun_path}}"
    prep_dir "$(dirname "$_wrapper")"
    prep_create "$_wrapper"
    printf '%s\n' "$_body" > "$_wrapper" || fatal "Failed to write the crun wrapper."
    chmod 755 "$_wrapper" || fatal "Failed to set permissions on the crun wrapper."
    _dvbox_wrapper="$_wrapper"
}

# installation
inresolve () {
	check_disk_space "$_upkgname"
	askpass
    davinciboxdeps
    prep_tmp_noram
    local clone_dir
    clone_dir="$(pwd)/davincibox"
    # A failed attempt leaves the clone and its multi-GB download behind;
    # git clone refuses a stale destination, so always start from scratch.
    rm -rf -- "$clone_dir"
    git clone https://github.com/zelikos/davincibox.git || die "Failed to download DaVinciBox."
    cd "$clone_dir" || die "Failed to enter DaVinciBox directory."
    getresolve
    rm -f -- "${_archive_run_name}.run"
    unzip -o "${_archive_name}.zip" || die "Failed to extract the DaVinci Resolve archive."
    chmod +x "${_archive_run_name}.run" || fatal "Failed to prepare the DaVinci Resolve installer."
    if is_nvidia; then
        # fix #1406 - upstream "unresolvable CDI devices" bug
        sed -i 's|--additional-flags "--device nvidia.com/gpu=all"|--additional-flags "--gpus all"|' setup.sh
        # fix podman issue #30233 - the CDI library in podman 6.2.0 injects a
        # "ridmap" option into CDI mounts that rootless crun cannot apply,
        # aborting the container start. Scope the spec-fixing wrapper to this
        # container through podman's --runtime flag.
        [[ -n "$_dvbox_wrapper" ]] || fatal "Failed to prepare the crun runtime wrapper."
        sed -i "s|--additional-flags \"|--additional-flags \"--runtime $_dvbox_wrapper |" setup.sh || fatal "Failed to patch the crun wrapper into setup.sh."
    fi
    chmod +x setup.sh
    if ./setup.sh "./${_archive_run_name}.run"; then
		distrobox_created davincibox
	else
		fatal "Failed to create container DaVinciBox"
	fi
	distrobox enter davincibox -- test -f /opt/resolve/bin/resolve \
		|| fatal "DaVinci Resolve installation did not complete in DaVinciBox."
	distrobox enter davincibox -- add-davinci-launcher distrobox
	local desktop_file="$HOME/.local/share/applications/DaVinciResolve.desktop"
	prep_edit "$desktop_file"
	if [ -f "$desktop_file" ]; then
		sed -i 's|^Exec=.*|Exec=distrobox-enter -n davincibox -- /opt/resolve/bin/resolve|' "$desktop_file" || fatal "Failed to patch app menu entry"
	fi

    if is_rocm_capable && ! is_nvidia; then
        distrobox enter davincibox -- bash -c "sudo dnf install -y rocm-comgr rocm-runtime rccl rocalution rocblas rocfft rocm-smi rocsolver rocsparse rocm-device-libs rocminfo rocm-hip hiprand rocm-opencl clinfo && sudo usermod -aG render,video \$USER"
        # stop to ensure usermod takes effect before usage of the software
        distrobox stop davincibox
    elif is_rusticl_capable && ! is_rocm_capable; then
        RUSTICL_CONTAINER=davincibox call_script rusticl || fatal "Failed to install Rusticl in DaVinciBox"
        if [[ -f "$desktop_file" ]]; then
            sed -i 's|^Exec=.*|Exec=distrobox-enter -n davincibox -- env RUSTICL_ENABLE=radeonsi /opt/resolve/bin/resolve|' "$desktop_file" || fatal "Failed to configure Rusticl launcher"
        fi
    fi

    cd "$HOME"
    rm -rf -- "$clone_dir"

    if [ "$_upkgname" = "davinci-resolve-studio" ]; then
        export AUTO_DVBOX=1
        # call_script resolveaac
        call_script resolvehw
    fi

    info "$finishmsg"
}
# menu
while true; do
	CHOICE=$(radioselect --no-default --title "AutoResolveBox" --text "Which version do you want to install?" "Free" "Studio" "$msg070") || exit 100

	case $CHOICE in
	"Free") _upkgname='davinci-resolve'
    	inresolve
		exit 0 ;;
	"Studio") _upkgname='davinci-resolve-studio'
	  	inresolve
    	exit 0 ;;
	"$msg070") exit 100 ;;
	*) echo "Invalid Option" ;;
	esac
done
