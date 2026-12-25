import sys

import uvicorn

from backend.app import app
from backend.core.config import SERVER_HOST, SERVER_LOG_PATH, SERVER_PORT

if __name__ == "__main__":
    if sys.stdout is None or sys.stderr is None:
        log_file = open(SERVER_LOG_PATH, "a", encoding="utf-8")
        if sys.stdout is None:
            sys.stdout = log_file
        if sys.stderr is None:
            sys.stderr = log_file
    uvicorn.run(app, host=SERVER_HOST, port=SERVER_PORT)
