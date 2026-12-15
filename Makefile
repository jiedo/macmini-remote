.PHONY: help app a install i ai devices d server run-server client run-client clean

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

clean:
	rm -rf $(SERVER_DIR)/.build $(SERVER_DIR)/build $(CLIENT_DIR)/.build $(CLIENT_DIR)/build $(PAD_DIR)/entry/build $(PAD_DIR)/build
