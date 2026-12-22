.PHONY: help app a install i ai devices d server run-server client run-client ios ios-test ios-sim ios-device ios-open clean

PAD_DIR     := pad-app
SERVER_DIR  := mac-server
CLIENT_DIR  := mac-client
BUNDLE_NAME := com.example.macminiremote
SIGNED_HAP  := $(PAD_DIR)/entry/build/default/outputs/default/entry-default-signed.hap
TARGET      ?=
T           ?=
P           ?=
HDC_SERVER  ?=
HDC         := hdc$(if $(HDC_SERVER), -s $(HDC_SERVER),)

IOS_DIR     := ios-app
IOS_PROJECT := $(IOS_DIR)/MacMiniRemote.xcodeproj
IOS_SCHEME  := MacMiniRemote
IOS_BUNDLE  := com.example.macminiremote.ios
IOS_DERIVED := $(IOS_DIR)/build/DerivedData
IOS_SIM     ?= iPhone 17 Pro
TEAM        ?=
DEVICE      ?=
IOS_SIM_APP := $(IOS_DERIVED)/Build/Products/Debug-iphonesimulator/MacMiniRemote.app
IOS_DEV_APP := $(IOS_DERIVED)/Build/Products/Release-iphoneos/MacMiniRemote.app

help:
	@echo "可用命令（括号内为简写）:"
	@echo "  make app (a)               编译 MatePad 端 (HarmonyOS HAP)"
	@echo "  make install (i)           自动识别/重连并安装启动 MatePad 端"
	@echo "  make ai                    编译 + 安装并启动（一条命令搞定）"
	@echo "  make i P=39157             指定 SSH 穿透端口安装（自动补全 127.0.0.1:端口）"
	@echo "  make i T=ip:port           指定任意设备安装（支持局域网 IP:端口 或 USB 序列号）"
	@echo "  make devices (d)           查看当前 hdc 设备列表及在线状态"
	@echo "  make server                编译并打包新的 Mac mini 端独立副本（端口自动递增，不覆盖旧包）"
	@echo "  make run-server            打包并启动新的 Mac mini 菜单栏服务端（不退出旧服务；可用 PORT=xxxx 指定端口）"
	@echo "  make client                编译并打包 macOS 客户端 (mac-client/build/MacMiniClient.app)"
	@echo "  make run-client            编译打包并启动 macOS 客户端"
	@echo "  make ios                   编译 iOS 端（模拟器，无需签名）"
	@echo "  make ios-test              测试 iOS 端 SSH 隧道（在本机启动临时 sshd）"
	@echo "  make ios-sim               编译并在模拟器中安装启动 iOS 端（IOS_SIM=\"iPhone 17 Pro\"）"
	@echo "  make ios-device TEAM=<团队ID> DEVICE=<UDID或名称>  签名编译并安装启动到 iPhone 真机"
	@echo "  make ios-open              用 Xcode 打开 iOS 工程"
	@echo "  make clean                 清理全部构建产物"

d: devices
devices:
	@$(HDC) list targets -v

a: app
app:
	cd $(PAD_DIR) && hvigorw assembleHap --mode module -p product=default -p buildMode=debug --no-daemon

ai: app install

i: install
install:
	@if [ ! -f "$(SIGNED_HAP)" ]; then \
		echo "未找到已签名的 HAP: $(SIGNED_HAP)"; \
		echo "请先用 DevEco Studio 为 $(BUNDLE_NAME) 生成自动签名，确保 build-profile.json5 中 products[0] 包含 \"signingConfig\": \"default\"，再执行 make a"; \
		exit 1; \
	fi
	@target="$(if $(P),127.0.0.1:$(P),$(if $(T),$(T),$(TARGET)))"; \
	if [ -n "$$target" ]; then \
		case "$$target" in \
			*:*) \
				if ! $(HDC) list targets -v | tr -d '\r' | awk -v t="$$target" '$$1 == t && $$3 == "Connected" { found=1 } END { exit !found }'; then \
					echo "正在连接设备: $$target ..."; \
					out=$$($(HDC) tconn "$$target" 2>&1 | tr -d '\r'); \
					echo "$$out"; \
					case "$$out" in *"[Fail]"*) exit 1 ;; esac; \
				fi \
				;; \
		esac; \
	else \
		connected=$$($(HDC) list targets -v | tr -d '\r' | awk '$$3 == "Connected" { print $$1 }'); \
		if [ -z "$$connected" ]; then \
			candidates=$$($(HDC) list targets -v | tr -d '\r' | awk '$$2 == "TCP" && $$3 == "Offline" { print $$1 }' | awk '/^127\.0\.0\.1:/ { print "0 " $$0; next } { print "1 " $$0 }' | sort | cut -d' ' -f2); \
			for c in $$candidates; do \
				host=$${c%:*}; port=$${c##*:}; \
				if nc -z -w 1 "$$host" "$$port" >/dev/null 2>&1; then \
					echo "尝试自动重连: $$c ..."; \
					out=$$($(HDC) tconn "$$c" 2>&1 | tr -d '\r'); \
					case "$$out" in *"[Fail]"*) ;; *) break ;; esac; \
				fi; \
			done; \
			connected=$$($(HDC) list targets -v | tr -d '\r' | awk '$$3 == "Connected" { print $$1 }'); \
		fi; \
		count=$$(printf '%s\n' "$$connected" | awk 'NF { c++ } END { print c+0 }'); \
		if [ "$$count" -eq 0 ]; then \
			echo "未检测到在线设备。当前 hdc 状态："; \
			$(HDC) list targets -v; \
			echo ""; \
			echo "快捷命令："; \
			echo "  SSH 穿透: make i P=<穿透端口>"; \
			echo "  局域网:   make i T=<IP>:<端口>"; \
			exit 1; \
		elif [ "$$count" -gt 1 ]; then \
			local_dev=$$(printf '%s\n' "$$connected" | awk '/^127\.0\.0\.1:/ { print; exit }'); \
			if [ -n "$$local_dev" ]; then \
				target="$$local_dev"; \
				echo "检测到多个在线设备，优先使用本地穿透设备: $$target"; \
			else \
				echo "检测到多个在线设备，请指定："; \
				printf '%s\n' "$$connected" | awk 'NF { print "  make i T=" $$1 }'; \
				exit 1; \
			fi; \
		else \
			target="$$connected"; \
		fi; \
	fi; \
	echo "正在安装到设备: $$target"; \
	$(HDC) -t "$$target" install -r "$(SIGNED_HAP)" && \
	$(HDC) -t "$$target" shell aa start -a EntryAbility -b "$(BUNDLE_NAME)"

server:
	cd $(SERVER_DIR) && ./run.sh --build-only

run-server:
	cd $(SERVER_DIR) && ./run.sh

client:
	cd $(CLIENT_DIR) && ./run.sh --build-only

run-client:
	cd $(CLIENT_DIR) && ./run.sh

# Keep the default ad-hoc signature: an unsigned app has no Keychain access and cannot store SSH keys.
ios:
	xcodebuild -project $(IOS_PROJECT) -scheme $(IOS_SCHEME) -configuration Debug \
		-sdk iphonesimulator -destination 'generic/platform=iOS Simulator' \
		-derivedDataPath $(IOS_DERIVED) build

ios-test:
	cd $(IOS_DIR)/SSHTunnelKit && swift test --scratch-path ../build/ssh-kit

ios-sim: ios
	@xcrun simctl boot "$(IOS_SIM)" 2>/dev/null || true
	@open -a Simulator
	xcrun simctl bootstatus "$(IOS_SIM)" -b >/dev/null
	xcrun simctl install "$(IOS_SIM)" "$(IOS_SIM_APP)"
	xcrun simctl launch "$(IOS_SIM)" $(IOS_BUNDLE)

ios-device:
	@if [ -z "$(TEAM)" ]; then \
		echo "请指定 Apple 开发团队 ID：make ios-device TEAM=XXXXXXXXXX DEVICE=<UDID或名称>"; \
		echo "（Xcode → Settings → Accounts 中查看 Team ID；免费 Apple ID 也可用于个人真机调试）"; \
		exit 1; \
	fi
	@if [ -z "$(DEVICE)" ]; then \
		echo "请指定设备：make ios-device TEAM=$(TEAM) DEVICE=<UDID或名称>，当前设备列表："; \
		xcrun devicectl list devices; \
		exit 1; \
	fi
	@# Build for the concrete device so Xcode registers its UDID in the team provisioning profile
	@# (a generic destination reuses a profile that may not contain this device -> 0xe8008012).
	@udid=$$(xcrun devicectl device info details --device "$(DEVICE)" 2>/dev/null | awk '/• udid:/ { print $$3; exit }'); \
	if [ -z "$$udid" ]; then \
		echo "无法获取设备 $(DEVICE) 的 UDID，请确认已通过数据线连接、解锁并处于 available 状态："; \
		xcrun devicectl list devices; \
		exit 1; \
	fi; \
	echo "==> 目标设备 UDID: $$udid"; \
	xcodebuild -project $(IOS_PROJECT) -scheme $(IOS_SCHEME) -configuration Release \
		-destination "id=$$udid" -derivedDataPath $(IOS_DERIVED) \
		-allowProvisioningUpdates -allowProvisioningDeviceRegistration DEVELOPMENT_TEAM=$(TEAM) build
	xcrun devicectl device install app --device "$(DEVICE)" "$(IOS_DEV_APP)"
	xcrun devicectl device process launch --device "$(DEVICE)" $(IOS_BUNDLE)

ios-open:
	open $(IOS_PROJECT)

clean:
	rm -rf $(IOS_DIR)/build $(SERVER_DIR)/.build $(SERVER_DIR)/build $(CLIENT_DIR)/.build $(CLIENT_DIR)/build $(PAD_DIR)/entry/build $(PAD_DIR)/build
