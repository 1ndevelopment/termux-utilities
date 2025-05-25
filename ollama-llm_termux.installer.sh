git clone https://github.com/ollama/ollama.git
cd ollama
./ollama serve &
read paused
./ollama run deepseek-r1:1.5b
