.PHONY: lint up down

DISC_SERVER_PORT ?= 8080
DISC_SERVER_PID := /tmp/nookplay-disc-server.pid
DISC_SERVER_LOG := /tmp/nookplay-disc-server.log

lint:
	swiftformat . --exclude Pods,Generated

up:
	@if [ -f $(DISC_SERVER_PID) ] && kill -0 $$(cat $(DISC_SERVER_PID)) 2>/dev/null; then \
		echo "Disc server is already running (PID $$(cat $(DISC_SERVER_PID))). Logs: $(DISC_SERVER_LOG)"; \
	else \
		nohup python3 -u tools/disc-server/disc_server.py --port $(DISC_SERVER_PORT) > $(DISC_SERVER_LOG) 2>&1 & \
		echo $$! > $(DISC_SERVER_PID); \
		echo "Disc server started on port $(DISC_SERVER_PORT) (PID $$!). Logs: $(DISC_SERVER_LOG)"; \
	fi

down:
	@if [ -f $(DISC_SERVER_PID) ]; then \
		PID=$$(cat $(DISC_SERVER_PID)); \
		if kill -0 $$PID 2>/dev/null; then \
			kill $$PID; \
			for i in 1 2 3 4 5 6; do \
				kill -0 $$PID 2>/dev/null || break; \
				sleep 0.3; \
			done; \
			if kill -0 $$PID 2>/dev/null; then \
				kill -9 $$PID 2>/dev/null || true; \
				pkill -f "dns-sd -R.*_nookplay-disc._tcp" 2>/dev/null || true; \
			fi; \
			echo "Disc server stopped (PID $$PID)."; \
		else \
			echo "Disc server was not running (cleaned up stale PID file)."; \
		fi; \
		rm -f $(DISC_SERVER_PID); \
	else \
		echo "Disc server is not running."; \
	fi