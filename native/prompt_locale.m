#import "prompt_locale.h"
#include <stdlib.h>
#include <string.h>

// The same grant can be offered under different labels. A first request
// for background location, for example, still presents a while-in-use choice.
static NSString *buttonTitle(NSString *permission, NSString *suffix, NSString *grant, NSUInteger count) {
    if ([permission isEqual:@"location"]) {
        if (count == 2) {
            if ([grant isEqual:@"granted"]) return @"Manter Apenas Durante o Uso";
            if ([grant isEqual:@"always"]) return @"Alterar para Permitir Sempre";
        } else if (count == 3) {
            if ([grant isEqual:@"once"]) return @"Permitir Uma Vez";
            if ([grant isEqual:@"granted"] || [grant isEqual:@"always"]) return @"Permitir Durante o Uso do App";
            if ([grant isEqual:@"denied"]) return @"Não Permitir";
        }
        return nil;
    }
    if ([suffix isEqual:@"deny"] && [grant isEqual:@"denied"])
        return [permission isEqual:@"tracking"] ? @"Pedir ao App para Não Rastrear" : @"Não Permitir";
    if ([permission isEqual:@"contacts"] && [suffix isEqual:@"learn-more"] && !grant.length)
        return @"Continuar";
    if ([suffix isEqual:@"limited"] && [grant isEqual:@"limited"]) {
        if ([permission isEqual:@"photos"]) return @"Selecionar Fotos";
        if ([permission isEqual:@"contacts"]) return @"Selecionar Contatos";
    }
    if ([suffix isEqual:@"allow"]) {
        if ([permission isEqual:@"calendar"] && [grant isEqual:@"limited"]) return @"Permitir";
        if (![grant isEqual:@"granted"]) return nil;
        if ([permission isEqual:@"contacts"]) return @"Compartilhar Todos os Contatos";
        if ([permission isEqual:@"photos"] || [permission isEqual:@"calendar"]) return @"Permitir Acesso Total";
        return @"Permitir";
    }
    return nil;
}

NSDictionary *appsim_prompt_localize(NSDictionary *original, NSString *permission, NSString *name) {
    const char *language = getenv("APPSIM_LANGUAGE");
    if (!language || strcmp(language, "pt-BR") != 0 || !name.length) return original;
    NSArray *buttons = original[@"buttons"];
    if (![buttons isKindOfClass:NSArray.class] || !buttons.count) return original;

    // Usage descriptions belong to the application. Only notifications and
    // the second contacts step include a system-supplied explanation.
    NSMutableDictionary *prompt = [original mutableCopy];
    if ([permission isEqual:@"notifications"]) {
        prompt[@"title"] = [NSString stringWithFormat:@"“%@” gostaria de enviar notificações", name];
        prompt[@"text"] = @"As notificações podem incluir alertas, sons e avisos nos ícones. "
                          @"Você pode configurar essas opções nos Ajustes.";
    } else if ([permission isEqual:@"contacts"] && ![original[@"staged"] boolValue]) {
        prompt[@"title"] = @"Como deseja compartilhar seus contatos?";
        prompt[@"text"] = @"Você pode selecionar os contatos que deseja compartilhar agora e adicionar "
                          @"outros depois. O acesso total permite que o app veja todos os seus contatos.";
    } else {
        NSDictionary *actions = @{
            @"camera": @"acesse sua câmera",
            @"microphone": @"acesse seu microfone",
            @"photos": @"acesse sua fototeca",
            @"photos-add": @"adicione fotos e vídeos à sua fototeca",
            @"contacts": @"acesse seus contatos",
            @"calendar": [original[@"staged"] boolValue] ? @"acesse seu calendário" :
                        @"adicione eventos ao seu calendário",
            @"reminders": @"acesse seus lembretes",
            @"motion": @"acesse seus dados de movimento e atividade física",
            @"speech": @"use o reconhecimento de fala para acessar o que você diz",
            @"tracking": @"rastreie sua atividade em apps e sites de outras empresas",
            @"location": buttons.count == 2 ? @"use sua localização mesmo quando você não estiver usando o app" :
                        @"use sua localização"
        };
        NSString *action = actions[permission];
        if (!action) return original;
        prompt[@"title"] = [NSString stringWithFormat:@"Permitir que “%@” %@?", name, action];
    }

    // Preserve button order, identifiers and replies. If the producer adds
    // an unknown action, keep the entire prompt in its original language.
    NSMutableArray *localized = [NSMutableArray arrayWithCapacity:buttons.count];
    for (NSArray *button in buttons) {
        if (![button isKindOfClass:NSArray.class] || button.count < 3 ||
            ![button[1] isKindOfClass:NSString.class] || ![button[2] isKindOfClass:NSString.class])
            return original;
        NSString *title = buttonTitle(permission, button[1], button[2], buttons.count);
        if (!title) return original;
        NSMutableArray *row = [button mutableCopy];
        row[0] = title;
        [localized addObject:[row copy]];
    }
    prompt[@"buttons"] = [localized copy];
    return [prompt copy];
}
