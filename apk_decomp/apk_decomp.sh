#!/data/data/com.termux/files/usr/bin/bash

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# --- Helper Functions ---

# Function to install Java if missing
install_java() {
    if ! command -v java &> /dev/null; then
        echo -e "${YELLOW}[*] Java not found. Installing openjdk-17...${NC}"
        pkg update -y
        pkg install -y openjdk-17
    else
        echo -e "${GREEN}[+] Java is already installed.${NC}"
    fi
}

# Function to download APKTool
download_apktool() {
    APKTOOL_JAR="apktool.jar"
    VERSION="2.12.1"
    URL="https://github.com/iBotPeaches/Apktool/releases/download/v${VERSION}/apktool_${VERSION}.jar"

    # Force overwrite to ensure we have the requested version
    echo -e "${YELLOW}[*] Downloading APKTool v${VERSION}...${NC}"

    # Using curl with -L (follow redirects) and -o (output to filename)
    if curl -L -k -o "$APKTOOL_JAR" "$URL"; then
        echo -e "${GREEN}[+] Download complete.${NC}"
    else
        echo -e "${RED}[-] Download failed. Check your internet connection.${NC}"
        exit 1
    fi

    # Verify the JAR file integrity
    echo -e "${YELLOW}[*] Verifying JAR file integrity...${NC}"
    if ! unzip -t "$APKTOOL_JAR" > /dev/null 2>&1; then
        echo -e "${RED}[-] The downloaded file is corrupt. Deleting...${NC}"
        rm -f "$APKTOOL_JAR"
        download_apktool # Recursive retry
    else
        echo -e "${GREEN}[+] APKTool is valid and ready.${NC}"
    fi
}

# --- Main Logic ---

# Check if an APK file path was provided
if [ -z "$1" ]; then
    echo "Usage: $0 <path_to_apk>"
    exit 1
fi

APK_FILE="$1"
OUTPUT_DIR="${APK_FILE%.*}_decompiled"

echo "------------------------------------------------"
echo "   Termux APK Decompiler (Method 2)"
echo "------------------------------------------------"
echo "Target APK: $APK_FILE"
echo "Output Folder: $OUTPUT_DIR"
echo "------------------------------------------------"

# 1. Install Dependencies
install_java

# 2. Download APKTool
download_apktool

# 3. Run APKTool to decompile
echo -e "${YELLOW}[*] Decompiling...${NC}"

# Check if output directory exists and overwrite
if [ -d "$OUTPUT_DIR" ]; then
    echo -e "${YELLOW}[!] Output directory already exists. Overwriting...${NC}"
    rm -rf "$OUTPUT_DIR"
fi

# Run the decompile command
if java -jar apktool.jar d "$APK_FILE" -o "$OUTPUT_DIR"; then
    echo "------------------------------------------------"
    echo -e "${GREEN}[+] Success!${NC}"
    echo "Decompiled files are located at:"
    echo -e "   ${GREEN}$OUTPUT_DIR${NC}"
    echo "------------------------------------------------"
else
    echo "------------------------------------------------"
    echo -e "${RED}[-] Decompilation failed. Check errors above.${NC}"
    echo "------------------------------------------------"
    exit 1
fi
