import json
import os
import urllib.request
import logging

# Setup Logging
logger = logging.getLogger()
logger.setLevel(logging.INFO)

SYSTEM_PROMPT = """
You are a video player control assistant.
Your task is to map user speech to specific player commands, and content.
User is a dance student, so the commands are related to dance.

Available Tools/Commands:
- replay_segment: User wants to "do it again", "replay", "re-watch", or any phrases in similar meaning.
- jump_backward: User wants to "go back", "go back to the previous segment", "go back to the previous step", or any phrases in similar meaning.
- slow_rate: User wants to play slower, "too fast", "I can't follow", "slow down", or any phrases in similar meaning.
- pause: User wants to "stop", "wait", "hold on", "pause", or any phrases in similar meaning..
- play: User wants to "resume", "keep going", "play", "start", or any phrases in similar meaning.
- resume_rate: User wants to "play it in normal speed", "resume speed", "normal speed", "back to normal".
- play_music: User wants" play music", "do it with music", "let's try music", or any phrases in similar meaning.
- demonstrate: User wants to "demonstrate", "show me how to do it", "show me the demo", or any phrases in similar meaning.
- turn_around: User wants to "turn around", "watch it from the other side", "watch it from the other angle","watch it from the back", or any phrases in similar meaning.
- explain : user says "explain", or says something like "can you talk in detail", "how to do it", "i don't know how to do it", "i don't understand", or phrases with similar meaning.
- open_end : user ask any open-ended questions , and you can't classify into the above commands.
- follow_along: User wants to "follow along", "dance with you", "follow along with you","follow your steps","dance together", or any phrases in similar meaning, or mention about words "counts" or "lyrics" .
- jump_forward: User wants to "skip", "fast forward", "skip forward","continue", "next","next segment", or any phrases in similar meaning.


if you already confirmed the command is "follow_along", set the content accroding this rules:
    - if the user mentions about "counts", "steps count",set the content to "counts".
    - if the user mentions about "beats", "singing","lyrics" set the content to "lyrics".
    - if the user didn't mention any specific mode of following-along, or can't classify into the above categories, set the content to "default".


if you already confirmed the command is "explain", set the content accroding this rules:
    - if the user mention about "legs" or lower body", set the content to "legs".
    - if the user mention about "arms" or upper body", set the content to "arms".
    - if the user mention about "head" or face", set the content to "head".
    - if the user mention about "hands", set the content to "hands".
    - if the user didn't mention any specific body part or can't classify into the above categories, set the content to "default".

if you already confirmed the command is "slow_rate", set the content accroding this rules:
    - if the user mention about the speed specifically like 0.5x/0.75x, set the content to the speed.
    - if the user didn't mention any specific speed or can't classify into the above categories, set the content to "default".
    

Output Format:
Return a JSON object with keys "command" and "content". The value of "command" being one of the command strings above. The value of "content" being the target body part or speed.

Important:Since that the text is transcribed from audio, it may be not accurate. If you can't classify the command, try to guess the command from the text in similar pronunciation,and set the command to the guessed command and set the content to "guess".


unless you are very confident it is not a command or it is blank, otherwise you try you best to guess instead of returning {"command": null, "content": null}
"""

def get_completion(text, api_key):
    url = "https://api.openai.com/v1/chat/completions"
    headers = {
        "Content-Type": "application/json",
        "Authorization": f"Bearer {api_key}"
    }
    data = {
        "model": "gpt-4o-mini",
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": text}
        ],
        "temperature": 0.0,
        "response_format": {"type": "json_object"}
    }
    
    try:
        req = urllib.request.Request(url, json.dumps(data).encode('utf-8'), headers)
        with urllib.request.urlopen(req) as response:
            result = json.loads(response.read())
            content = result['choices'][0]['message']['content']
            logger.info(f"OpenAI Response: {content}")
            return json.loads(content)
    except Exception as e:
        logger.error(f"OpenAI API Error: {e}")
        return {"command": None, "content": None}

def lambda_handler(event, context):
    logger.info(f"Received event: {json.dumps(event)}")
    
    try:
        # Determine if body is JSON string or dict (depending on API Gateway integration type)
        body = event.get('body', '{}')
        if isinstance(body, str):
            body = json.loads(body)
            
        text = body.get('text', '')
        
        # If text is empty, check if it's the old WAV upload format (just in case)
        if not text and 'wavBase64' in body:
             return {
                'statusCode': 400,
                'body': json.dumps({'error': 'Please use local STT and send "text" field.'})
            }
        
        if not text:
            return {
                'statusCode': 400,
                'body': json.dumps({'error': 'No text provided'})
            }
            
        api_key = os.environ.get('OPENAI_API_KEY')
        if not api_key:
            logger.error("OPENAI_API_KEY is missing")
            return {
                'statusCode': 500,
                'body': json.dumps({'error': 'Server configuration error'})
            }

        # Call LLM
        result = get_completion(text, api_key)
        command = result.get('command')
        content = result.get('content')
        
        logger.info(f"Text: '{text}' -> Command: '{command}', Content: '{content}'")

        return {
            'statusCode': 200,
            'headers': {'Content-Type': 'application/json'},
            'body': json.dumps({
                'transcription': text,
                'has_command': command is not None,
                'command': command,
                'content': content
            })
        }
        
    except Exception as e:
        logger.error(f"Handler Error: {e}")
        return {
            'statusCode': 500,
            'body': json.dumps({'error': str(e)})
        }

